# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Geocoding::NeighborReuse do
  subject(:candidate) { described_class.find(point) }

  let(:latitude) { 40.7128 }
  let(:longitude) { -74.0060 }
  let(:point) do
    create(:point, latitude: latitude, longitude: longitude).tap do |created|
      created.update_columns(city: nil, country_name: nil, country_id: nil)
      created.reload
    end
  end

  let(:neighbor_attributes) do
    {
      city: 'New York',
      country: 'United States',
      reverse_geocoded_at: Time.current,
      geodata: {
        'type' => 'Feature',
        'geometry' => { 'type' => 'Point', 'coordinates' => [longitude + 0.00001, latitude + 0.00001] },
        'properties' => { 'city' => 'New York', 'country' => 'United States' }
      }
    }
  end

  before do
    InstanceSettings::Resolver.set(:reverse_geocoding_reuse, true)
  end

  context 'when a geocoded point is in the same 4-decimal cell' do
    let!(:neighbor) do
      create(:point, **neighbor_attributes.merge(latitude: latitude + 0.00003, longitude: longitude + 0.00002))
    end

    it 'returns the neighbour answer' do
      expect(candidate).to have_attributes(
        id: neighbor.id,
        city: 'New York',
        country_name: 'United States',
        country_id: neighbor.country_id
      )
    end

    it 'reuses across users' do
      neighbor.update_columns(user_id: create(:user).id)

      expect(candidate).to be_present
    end

    it 'reports the distance from the point' do
      expect(candidate.meters).to be_between(0, 10)
    end
  end

  context 'when the nearest point is in another 4-decimal cell' do
    let!(:neighbor) do
      create(:point, **neighbor_attributes.merge(latitude: latitude + 0.00011, longitude: longitude))
    end

    it 'does not reuse it' do
      expect(candidate).to be_nil
    end
  end

  context 'when the neighbour has no usable answer' do
    let!(:neighbor) do
      create(:point, **neighbor_attributes.merge(
        city: nil, country: nil, geodata: {}, latitude: latitude, longitude: longitude
      ))
    end

    it 'does not reuse it' do
      expect(candidate).to be_nil
    end
  end

  context 'when the neighbour is less accurate than the cap' do
    let!(:neighbor) do
      create(:point, **neighbor_attributes.merge(
        latitude: latitude, longitude: longitude, accuracy: 500
      ))
    end

    it 'does not reuse it by default' do
      expect(candidate).to be_nil
    end

    it 'reuses it when the operator raises the cap' do
      InstanceSettings::Resolver.set(:reverse_geocoding_reuse_max_accuracy_m, 600)

      expect(candidate).to be_present
    end
  end

  context 'when reuse is disabled' do
    let!(:neighbor) do
      create(:point, **neighbor_attributes.merge(latitude: latitude, longitude: longitude))
    end

    before do
      InstanceSettings::Resolver.set(:reverse_geocoding_reuse, false)
    end

    it 'does nothing' do
      expect(candidate).to be_nil
    end
  end

  context 'with a different precision' do
    let!(:neighbor) do
      create(:point, **neighbor_attributes.merge(latitude: latitude + 0.0004, longitude: longitude))
    end

    before do
      InstanceSettings::Resolver.set(:reverse_geocoding_reuse_precision, 3)
    end

    it 'matches a wider cell' do
      expect(candidate).to be_present
    end
  end

  context 'at the antimeridian' do
    let(:longitude) { 179.99999 }
    let!(:neighbor) do
      create(:point, **neighbor_attributes.merge(latitude: latitude, longitude: 179.99998))
    end

    it 'leaves the point to the provider instead of wrapping the cell' do
      expect(candidate).to be_nil
    end
  end
end
