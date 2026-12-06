# frozen_string_literal: true

module Geocoding
  # Reuses the answer of an already-geocoded point in the same small coordinate
  # cell instead of asking a provider again. Revisits make this the common case:
  # a new point is usually metres from a point geocoded on an earlier pass.
  #
  # The points table is the cache. No provider, Redis, or sidecar is involved.
  class NeighborReuse
    DEFAULT_PRECISION = 4
    DEFAULT_MAX_SOURCE_ACCURACY_M = 100

    Candidate = Struct.new(:id, :city, :country_name, :country_id, :geodata, :meters,
                           keyword_init: true)

    class << self
      def find(point)
        return nil unless enabled?
        return nil if point.lat.nil? || point.lon.nil?

        precision = precision_setting
        delta = 0.5 * (10.0**-precision)
        # An envelope touching the antimeridian or a pole would wrap or exceed
        # the valid range, so leave those rare points to the provider.
        return nil if point.lon.abs > 180 - delta || point.lat.abs > 90 - delta

        cell_lon = point.lon.round(precision)
        cell_lat = point.lat.round(precision)
        row = ActiveRecord::Base.connection.select_one(
          ActiveRecord::Base.sanitize_sql_array(
            [
              SQL,
              point.lon, point.lat,
              cell_lon - delta, cell_lat - delta,
              cell_lon + delta, cell_lat + delta,
              point.id,
              max_source_accuracy
            ]
          )
        )
        return nil if row.nil?

        Candidate.new(
          id: row['id'],
          city: row['city'],
          country_name: row['country_name'],
          country_id: row['country_id'],
          geodata: parse_geodata(row['geodata']),
          meters: row['meters'].to_f
        )
      end

      def enabled?
        InstanceSettings::Resolver.value(:reverse_geocoding_reuse)
      end

      private

      def precision_setting
        precision = InstanceSettings::Resolver.value(:reverse_geocoding_reuse_precision)
        precision.is_a?(Integer) ? precision : DEFAULT_PRECISION
      end

      def max_source_accuracy
        accuracy = InstanceSettings::Resolver.value(:reverse_geocoding_reuse_max_accuracy_m)
        accuracy.is_a?(Integer) ? accuracy : DEFAULT_MAX_SOURCE_ACCURACY_M
      end

      # A raw select_one does not know the column type, so jsonb may arrive as
      # text instead of a Hash.
      def parse_geodata(raw)
        case raw
        when Hash then raw
        when String then JSON.parse(raw)
        else {}
        end
      rescue JSON::ParserError
        {}
      end
    end

    # The envelope is the cell a point with `precision` decimal places rounds
    # into. `&&` is the bounding-box operator and uses the existing GiST index
    # on points.lonlat; `<->` is the geography distance operator in metres.
    SQL = <<~SQL.squish
      WITH origin AS (
        SELECT ST_SetSRID(ST_MakePoint(?, ?), 4326)::geography AS point
      ), cell AS (
        SELECT ST_MakeEnvelope(?, ?, ?, ?, 4326)::geography AS box
      )
      SELECT p.id, p.city, p.country_name, p.country_id, p.geodata,
             ST_Distance(p.lonlat, origin.point) AS meters
      FROM points p, origin, cell
      WHERE p.id <> ?
        AND p.reverse_geocoded_at IS NOT NULL
        AND p.city IS NOT NULL
        AND p.city <> ''
        AND p.geodata <> '{}'::jsonb
        AND (p.geodata ->> 'error') IS NULL
        AND (p.accuracy IS NULL OR p.accuracy <= ?)
        AND p.lonlat && cell.box
      ORDER BY p.lonlat <-> origin.point
      LIMIT 1
    SQL
  end
end
