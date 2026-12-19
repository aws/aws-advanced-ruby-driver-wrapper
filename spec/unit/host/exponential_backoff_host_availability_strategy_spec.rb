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
  # The monotonic clock value the examples start at.
  let(:clock_start) { 1000.0 }
  let(:now) { [clock_start] }

  # Moves the stubbed monotonic clock to the given number of seconds after the clock start.
  def clock_at(seconds)
    now[0] = clock_start + seconds
  end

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

    it 'reports an unavailable host as unavailable before the first backoff period ends' do
      s = strategy(initial_backoff_time_sec: 3)
      s.host_availability = unavailable
      clock_at(2.9)
      expect(s.host_availability(unavailable)).to eq(unavailable)
    end

    it 'reports an unavailable host as available after the first backoff period ends' do
      s = strategy(initial_backoff_time_sec: 3)
      s.host_availability = unavailable
      clock_at(3.001)
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'uses the first backoff period, from when it was created or reset, before any failure is counted' do
      s = strategy(initial_backoff_time_sec: 3)
      clock_at(2.9)
      expect(s.host_availability(unavailable)).to eq(unavailable)
      clock_at(3.001)
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'does not overflow with a huge number of failures in a row' do
      s = strategy(max_retries: 5000, initial_backoff_time_sec: 3)
      4999.times do |i|
        clock_at(i * 301.0)
        s.observe_availability(available)
        s.host_availability = unavailable
      end

      expect { expect(s.host_availability(unavailable)).to eq(unavailable) }.not_to output.to_stderr
    end

    it 'doubles the backoff period each time a retry fails' do
      s = strategy(initial_backoff_time_sec: 6)
      s.host_availability = unavailable
      # The retry after the first backoff period of 6 seconds fails.
      clock_at(6.1)
      s.host_availability = unavailable

      # Doubled to 12 seconds after the second failure.
      clock_at(6.1 + 11.9)
      expect(s.host_availability(unavailable)).to eq(unavailable)
      clock_at(6.1 + 12.1)
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'does not count a failure reported while the host is backing off, or extend the backoff period' do
      s = strategy(initial_backoff_time_sec: 6)
      s.host_availability = unavailable
      clock_at(5)
      s.host_availability = unavailable

      # Still the first backoff period of 6 seconds from the first failure.
      clock_at(6.1)
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'counts many failures reported at once as one' do
      s = strategy(max_retries: 2, initial_backoff_time_sec: 3)
      20.times { s.host_availability = unavailable }

      clock_at(6.1)
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'counts many failures reported at once from different threads as one' do
      s = strategy(max_retries: 2, initial_backoff_time_sec: 3)
      Array.new(20) { Thread.new { s.host_availability = unavailable } }.each(&:join)

      clock_at(6.1)
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'counts a failure reported while backing off after a refresh showed the host as available' do
      s = strategy(initial_backoff_time_sec: 6)
      s.host_availability = unavailable
      # For example, the unavailable mark expired, so the host was retried.
      clock_at(2)
      s.observe_availability(available)
      s.host_availability = unavailable

      # A second failure, so the period doubles to 12 seconds from it.
      clock_at(2 + 11.9)
      expect(s.host_availability(unavailable)).to eq(unavailable)
      clock_at(2 + 12.1)
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'measures the backoff period from the last time the host was marked' do
      s = strategy(initial_backoff_time_sec: 6)
      clock_at(100)
      s.host_availability = unavailable

      # The first backoff period of 6 seconds, from the mark at 100.
      clock_at(100 + 5.9)
      expect(s.host_availability(unavailable)).to eq(unavailable)
      clock_at(100 + 6.1)
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'reports the host as unavailable once it has been marked unavailable max_retries times' do
      s = strategy(max_retries: 1, initial_backoff_time_sec: 3)
      s.host_availability = unavailable
      s.host_availability = unavailable

      clock_at(1_000_000)
      expect(s.host_availability(unavailable)).to eq(unavailable)
    end

    it 'resets the backoff once the host is marked available' do
      s = strategy(max_retries: 1, initial_backoff_time_sec: 3)
      s.host_availability = unavailable
      s.host_availability = available

      clock_at(3.1)
      expect(s.host_availability(unavailable)).to eq(available)
    end
  end

  describe '#observe_availability' do
    it 'counts the first refresh that shows the host as unavailable as a failure' do
      s = strategy(initial_backoff_time_sec: 6)
      clock_at(100)
      s.observe_availability(unavailable)

      clock_at(100 + 5.9)
      expect(s.host_availability(unavailable)).to eq(unavailable)
      clock_at(100 + 6.1)
      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'does not count a refresh that shows the same unavailable mark again' do
      s = strategy(initial_backoff_time_sec: 3)
      s.host_availability = unavailable
      # After the backoff period ends, without a retry.
      clock_at(10)
      s.observe_availability(unavailable)

      expect(s.host_availability(unavailable)).to eq(available)
    end

    it 'does not reset the count of failures when a refresh shows the host as available' do
      s = strategy(max_retries: 2, initial_backoff_time_sec: 3)
      s.host_availability = unavailable
      s.observe_availability(available)
      clock_at(10)
      s.host_availability = unavailable

      # The second failure in a row reaches max_retries.
      clock_at(1_000_000)
      expect(s.host_availability(unavailable)).to eq(unavailable)
    end

    it 'counts a new unavailable mark after a refresh showed the host as available' do
      s = strategy(initial_backoff_time_sec: 6)
      s.host_availability = unavailable
      clock_at(10)
      s.observe_availability(available)
      s.observe_availability(unavailable)

      # A second failure, so the period doubles to 12 seconds from it.
      clock_at(10 + 11.9)
      expect(s.host_availability(unavailable)).to eq(unavailable)
    end
  end

  describe '#initialize' do
    it 'uses the defaults' do
      expect(strategy).to have_attributes(max_retries: 5, initial_backoff_time_sec: 60.0)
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

      clock_at(6.1)
      expect(host.availability).to eq(available)
      expect(host.raw_availability).to eq(unavailable)
    end

    it 'does not count a raw availability restore as a change' do
      s = strategy(initial_backoff_time_sec: 3)
      host = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'h', availability_strategy: s)
      host.availability = unavailable

      clock_at(5)
      host.raw_availability = unavailable

      clock_at(6.1)
      expect(host.availability).to eq(available)
    end
  end
end
