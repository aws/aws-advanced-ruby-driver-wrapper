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

require_relative 'host_availability'
require_relative 'host_availability_strategy'

module AwsAdvancedRubyDriverWrapper
  module Host
    # A host availability strategy that lets an unavailable host be retried after a backoff period.
    #
    # While a host is marked {HostAvailability::UNAVAILABLE}, it is reported as unavailable until its backoff
    # period ends, then as available so that host selectors try it again. Each time the host is marked
    # unavailable, the backoff period doubles: it lasts +initial_backoff_time_sec * 2**n+ seconds, where +n+ is
    # the number of times in a row the host has been marked unavailable. Once +n+ reaches +max_retries+, the
    # host is reported as unavailable until it is marked available again, which resets +n+ to 0.
    #
    # The wrapper forgets that a host was marked unavailable on the first host list refresh at least 5 minutes after
    # the last time it was, and from then on reports the host as available. So in practice, a backoff period lasts
    # at most 5 minutes, and a host that has reached +max_retries+ is retried on that refresh.
    #
    # The strategy does not check hosts itself: whoever connects to the host marks it available or unavailable.
    # One instance tracks one host. It is safe to use from multiple threads.
    class ExponentialBackoffHostAvailabilityStrategy < HostAvailabilityStrategy
      NAME = 'exponential_backoff'
      DEFAULT_MAX_RETRIES = 5
      DEFAULT_INITIAL_BACKOFF_TIME_SEC = 30.0

      attr_reader :max_retries, :initial_backoff_time_sec

      # @param max_retries [Integer] the number of times in a row the host can be marked unavailable before it is no
      #   longer retried after a backoff period, so the host is retried at most +max_retries - 1+ times that way.
      #   Must be at least 1; 1 disables those retries.
      # @param initial_backoff_time_sec [Numeric] the base backoff period in seconds. Must be positive.
      # @raise [ArgumentError] if either value is out of range.
      def initialize(max_retries: DEFAULT_MAX_RETRIES, initial_backoff_time_sec: DEFAULT_INITIAL_BACKOFF_TIME_SEC)
        super()
        unless max_retries.is_a?(Integer) && max_retries >= 1
          raise ArgumentError, "max_retries must be an integer greater than or equal to 1, got: #{max_retries.inspect}"
        end
        unless initial_backoff_time_sec.is_a?(Numeric) && initial_backoff_time_sec.positive?
          raise ArgumentError, "initial_backoff_time_sec must be a positive number, got: #{initial_backoff_time_sec.inspect}"
        end

        @max_retries = max_retries
        @initial_backoff_time_sec = initial_backoff_time_sec
        @unavailable_count = 0
        @last_changed = monotonic_now
        @mutex = Mutex.new
      end

      # @param raw_host_availability [Symbol] the availability the host was last marked with.
      # @return [Symbol] {HostAvailability::AVAILABLE} if the host is available or its backoff period has ended,
      #   otherwise {HostAvailability::UNAVAILABLE}.
      def host_availability(raw_host_availability)
        return HostAvailability::AVAILABLE if raw_host_availability == HostAvailability::AVAILABLE

        @mutex.synchronize do
          return HostAvailability::UNAVAILABLE if @unavailable_count >= @max_retries

          backoff_sec = (2**@unavailable_count) * @initial_backoff_time_sec
          return HostAvailability::AVAILABLE if monotonic_now > @last_changed + backoff_sec
        end

        raw_host_availability
      end

      # Records that the host was marked with the given availability, starting a new backoff period.
      #
      # @param host_availability [Symbol] {HostAvailability::AVAILABLE} or {HostAvailability::UNAVAILABLE}.
      def host_availability=(host_availability)
        @mutex.synchronize do
          @last_changed = monotonic_now
          if host_availability == HostAvailability::AVAILABLE
            @unavailable_count = 0
          else
            @unavailable_count += 1
          end
        end
      end

      private

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
