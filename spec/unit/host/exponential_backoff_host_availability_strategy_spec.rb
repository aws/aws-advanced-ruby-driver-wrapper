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
require 'aws_advanced_ruby_driver_wrapper/host/exponential_backoff_host_availability_strategy'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'

RSpec.describe AwsAdvancedRubyDriverWrapper::Host::ExponentialBackoffHostAvailabilityStrategy do
  let(:available) { AwsAdvancedRubyDriverWrapper::Host::HostAvailability::AVAILABLE }
  let(:unavailable) { AwsAdvancedRubyDriverWrapper::Host::HostAvailability::UNAVAILABLE }
  let(:now) { [1000.0] }

  before do
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now.first }
  end

  def strategy(**)
    described_class.new(**)
  end

  describe '#host_availability' do
    it 'reports an available host as available' do
      expect(strategy.host_availability(available)).to eq(available)
    end

    it 'reports an unavailable host as unavailable before the backoff period ends' do
      s = strategy(initial_backoff_time_sec: 3)
      now[0] = 1002.5
      expect(s.host_availability(unavailable)).to eq(unavailable)
    end

    it 'reports an unavailable host as available after the backoff period ends' do
      s = strategy(initial_backoff_time_sec: 3)
      now[0] = 1003.001
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'doubles the backoff period each time the host is marked unavailable' do
      s = strategy(initial_backoff_time_sec: 3)
      s.host_availability = unavailable
      s.host_availability = unavailable

      # 3 * 2**2 seconds after the last change.
      now[0] = 1011.9
      expect(s.host_availability(unavailable)).to eq(unavailable)
      now[0] = 1012.1
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'measures the backoff period from the last time the host was marked' do
      s = strategy(initial_backoff_time_sec: 3)
      now[0] = 1100.0
      s.host_availability = unavailable

      now[0] = 1105.9
      expect(s.host_availability(unavailable)).to eq(unavailable)
      now[0] = 1106.1
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'reports the host as unavailable once it has been marked unavailable max_retries times' do
      s = strategy(max_retries: 1, initial_backoff_time_sec: 3)
      s.host_availability = unavailable
      s.host_availability = unavailable

      now[0] = 1_000_000.0
      expect(s.host_availability(unavailable)).to eq(unavailable)
    end

    it 'resets the backoff once the host is marked available' do
      s = strategy(max_retries: 1, initial_backoff_time_sec: 3)
      s.host_availability = unavailable
      s.host_availability = available

      now[0] = 1003.1
      expect(s.host_availability(unavailable)).to eq(available)
    end
  end

  describe '#initialize' do
    it 'uses the defaults' do
      expect(strategy).to have_attributes(max_retries: 5, initial_backoff_time_sec: 30.0)
    end

    [0, -1, 1.5, '5', nil].each do |value|
      it "rejects max_retries of #{value.inspect}" do
        expect { strategy(max_retries: value) }.to raise_error(ArgumentError, /max_retries/)
      end
    end

    [0, -0.5, '30', nil].each do |value|
      it "rejects initial_backoff_time_sec of #{value.inspect}" do
        expect { strategy(initial_backoff_time_sec: value) }.to raise_error(ArgumentError, /initial_backoff_time_sec/)
      end
    end
  end

  describe 'on a HostInfo' do
    it 'reports the host as available after the backoff period without changing its raw availability' do
      host = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'h', availability_strategy: strategy(initial_backoff_time_sec: 3))
      host.availability = unavailable

      now[0] = 1006.1
      expect(host.availability).to eq(available)
      expect(host.raw_availability).to eq(unavailable)
    end

    it 'does not count a raw availability restore as a change' do
      s = strategy(initial_backoff_time_sec: 3)
      host = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'h', availability_strategy: s)
      host.availability = unavailable

      now[0] = 1005.0
      host.raw_availability = unavailable

      now[0] = 1006.1
      expect(host.availability).to eq(available)
    end
  end
end
