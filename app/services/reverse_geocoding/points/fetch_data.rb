# frozen_string_literal: true

class ReverseGeocoding::Points::FetchData
  attr_reader :point

  def initialize(point_id, force: false)
    @force = force
    @point = Point.find(point_id)
  rescue ActiveRecord::RecordNotFound => e
    ExceptionReporter.call(e)

    Rails.logger.error("Point with id #{point_id} not found: #{e.message}")
  end

  def call
    stale_retries = 0
    begin
      return if point.blank?
      return if point.reverse_geocoded? && !@force
      return unless point.timestamp.present? && point.lonlat.present?

      update_point_with_geocoding_data
    rescue ActiveRecord::StaleObjectError => e
      stale_retries += 1
      if stale_retries > WRITE_MAX_RETRIES
        Rails.logger.error("Reverse geocoding error for point #{point.id}: #{e.message}")
        ExceptionReporter.call(e)
        return
      end

      # The provider response belongs to the old location. Read the current
      # point and repeat the lookup instead of retrying only the stale write.
      @point = Point.find_by(id: point.id)
      retry
    end
  end

  private

  WRITE_MAX_RETRIES = 3
  WRITE_CONTENTION_ERRORS = [
    ActiveRecord::Deadlocked,
    ActiveRecord::LockWaitTimeout,
    ActiveRecord::QueryCanceled
  ].freeze

  def update_point_with_geocoding_data
    if (neighbor = geocoding_neighbor)
      persist_geocoding(reuse_attributes(neighbor))
      return
    end

    response = Geocoding::Search.call(user: point.user_id, query: [point.lat, point.lon]).first

    if response.blank?
      with_write_retry { point.update!(reverse_geocoded_at: Time.current) }
      invalidate_point_tiles
      return
    end

    return if response.data['error'].present?

    country_record = find_country(response) if response.country

    persist_geocoding(
      city: response.city,
      country_name: Countries::NameAliases.canonical(response.country),
      country_id: country_record&.id,
      geodata: DawarichSettings.store_geodata? ? response.data : {}
    )
  rescue *ReverseGeocoding::ProviderErrors::TRANSIENT => e
    Rails.logger.warn("Reverse geocoding provider error for point #{point.id}: #{e.message}")
  rescue OpenSSL::SSL::SSLError => e
    if ReverseGeocoding::ProviderErrors.transient_tls?(e)
      Rails.logger.warn("Reverse geocoding provider error for point #{point.id}: #{e.message}")
    else
      Rails.logger.error("Reverse geocoding error for point #{point.id}: #{e.message}")
      ExceptionReporter.call(e)
    end
  rescue ActiveRecord::StaleObjectError
    raise
  rescue Geocoding::Cooldown::Active
    # The provider's refusal was reported when it started the cooldown; the
    # point stays ungeocoded for the run that resumes the backlog when the
    # cooldown ends, instead of reporting every point skipped meanwhile.
    Rails.logger.info("Reverse geocoding skipped for point #{point.id}: provider is over its limit")
    remember_forced_lookup
  rescue Geocoder::OverQueryLimitError => e
    Rails.logger.error("Reverse geocoding error for point #{point.id}: #{e.message}")
    ExceptionReporter.call(e)
    remember_forced_lookup
  rescue StandardError => e
    Rails.logger.error("Reverse geocoding error for point #{point.id}: #{e.message}")
    ExceptionReporter.call(e)
  end

  def persist_geocoding(attributes)
    with_write_retry do
      point.update!(attributes.merge(reverse_geocoded_at: Time.current))
      if point.saved_change_to_city? || point.saved_change_to_country_name? || point.saved_change_to_country_id?
        user_id = point.user_id
        timestamp = point.timestamp
        ActiveRecord.after_all_transactions_commit { Stats::GeocodedDays.mark(user_id, timestamp) }
      end
    end
    invalidate_point_tiles
  end

  def reuse_attributes(neighbor)
    country = point.country

    {
      city: neighbor.city,
      # The point's own country was resolved locally by #set_country; the
      # neighbour's name is only a fallback when this point has none.
      country_name: country&.name || neighbor.country_name,
      country_id: country&.id || neighbor.country_id,
      geodata: DawarichSettings.store_geodata? ? relocate_geodata(neighbor.geodata, point) : {}
    }
  end

  # The neighbour's GeoJSON describes the neighbour's coordinates. Move the
  # geometry onto this point so stored geodata matches the row it belongs to.
  def relocate_geodata(data, point)
    return {} unless data.is_a?(Hash)

    copy = data.deep_dup
    feature = copy['features'].is_a?(Array) ? copy['features'].first : copy
    return copy unless feature.is_a?(Hash)

    feature['geometry']['coordinates'] = [point.lon, point.lat] if feature['geometry'].is_a?(Hash)

    if feature['lat'].present? && feature['lon'].present?
      feature['lat'] = point.lat.to_s
      feature['lon'] = point.lon.to_s
    end

    copy
  end

  def geocoding_neighbor
    return if @force

    Geocoding::NeighborReuse.find(point)
  rescue StandardError => e
    # Reuse is an optimization, not a dependency: a failed lookup should still
    # let the point make its normal provider request.
    Rails.logger.warn("Neighbor reuse lookup failed for point #{point.id}: #{e.message}")
    nil
  end

  # A forced lookup targets a point the backlog scan cannot see, and a force
  # re-run can cover millions of them, so the point is left alone and the resume
  # job picks the run up from here. An ungeocoded point is already in the backlog.
  def remember_forced_lookup
    Points::ResumeReverseGeocodingJob.remember_forced_run(point.user_id, point.id) if @force && point.reverse_geocoded?
  end

  def invalidate_point_tiles
    user_id = point.user_id
    timestamp = point.timestamp
    ActiveRecord.after_all_transactions_commit { Points::TileEpoch.bump(user_id, timestamps: [timestamp]) }
  end

  def find_country(response)
    code = begin
      response.country_code if response.respond_to?(:country_code)
    rescue StandardError
      nil
    end

    country = Country.matching_name(response.country)
    country = nil if code.present? && country&.iso_a2 != code.upcase
    country ||= Country.without_geom.find_by(iso_a2: code.upcase) if code.present?

    if country.nil?
      Rails.logger.warn(
        "[ReverseGeocoding] no country record for #{response.country.inspect}; " \
        'add it to Countries::NameAliases if it is a known naming variant'
      )
    end

    country
  end

  def with_write_retry
    retries = 0
    begin
      yield
    rescue *WRITE_CONTENTION_ERRORS => e
      retries += 1
      raise e if retries > WRITE_MAX_RETRIES

      sleep((0.1 * retries) + (rand * 0.05))
      retry
    end
  end
end
