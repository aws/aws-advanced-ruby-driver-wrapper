# frozen_string_literal: true

#  Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
#
#  Licensed under the Apache License, Version 2.0 (the "License").
#  You may not use this file except in compliance with the License.
#  You may obtain a copy of the License at
#
#  http://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
#  limitations under the License.

require_relative '../../spec_helper'
require 'aws_advanced_ruby_driver_wrapper/host/host_availability_strategy_factory'

RSpec.describe AwsAdvancedRubyDriverWrapper::Host::HostAvailabilityStrategyFactory do
  let(:simple_class) { AwsAdvancedRubyDriverWrapper::Host::HostAvailabilityStrategy }
  let(:exponential_class) { AwsAdvancedRubyDriverWrapper::Host::ExponentialBackoffHostAvailabilityStrategy }

  describe '.create' do
    [nil, {}, { default_host_availability_strategy: '' }, { default_host_availability_strategy: '  ' }].each do |props|
      it "creates the pass-through strategy for #{props.inspect}" do
        expect(described_class.create(props)).to be_instance_of(simple_class)
      end
    end

    it 'creates the exponential backoff strategy with the default settings' do
      strategy = described_class.create(default_host_availability_strategy: 'exponential_backoff')

      expect(strategy).to be_instance_of(exponential_class)
      expect(strategy).to have_attributes(max_retries: 5, initial_backoff_time_sec: 30.0)
    end

    it 'matches the strategy name in any casing and with surrounding whitespace' do
      expect(described_class.create(default_host_availability_strategy: " Exponential_Backoff\n")).to be_instance_of(exponential_class)
    end

    it 'applies the configured settings, given as strings' do
      strategy = described_class.create(
        default_host_availability_strategy: 'exponential_backoff',
        host_availability_strategy_max_retries: '3',
        host_availability_strategy_initial_backoff_time_sec: '1.5'
      )

      expect(strategy).to have_attributes(max_retries: 3, initial_backoff_time_sec: 1.5)
    end

    it 'creates a new strategy on each call' do
      props = { default_host_availability_strategy: 'exponential_backoff' }

      expect(described_class.create(props)).not_to be(described_class.create(props))
    end
  end

  describe '.settings' do
    it 'is empty when no strategy is named' do
      expect(described_class.settings({})).to eq({})
    end

    it 'gives the settings of the strategy the properties name' do
      settings = described_class.settings(default_host_availability_strategy: 'exponential_backoff',
                                          host_availability_strategy_max_retries: '3')

      expect(settings).to eq(max_retries: 3, initial_backoff_time_sec: 30.0)
    end
  end

  describe '.configured?' do
    it 'is false when no strategy is named' do
      expect(described_class.configured?(nil)).to be(false)
      expect(described_class.configured?({})).to be(false)
      expect(described_class.configured?(default_host_availability_strategy: '')).to be(false)
    end

    it 'is true when a strategy is named' do
      expect(described_class.configured?(default_host_availability_strategy: 'exponential_backoff')).to be(true)
    end
  end
end
