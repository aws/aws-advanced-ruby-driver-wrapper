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

require_relative '../property_definition'
require_relative 'host_availability_strategy'
require_relative 'exponential_backoff_host_availability_strategy'

module AwsAdvancedRubyDriverWrapper
  module Host
    # Creates the host availability strategy configured by the default_host_availability_strategy property.
    module HostAvailabilityStrategyFactory
      module_function

      # @param props [Hash, nil] the connection's wrapper properties.
      # @return [Boolean] whether the properties configure a strategy other than the default pass-through one.
      def configured?(props)
        !strategy_name(props).empty?
      end

      # @param props [Hash, nil] the connection's wrapper properties.
      # @return [HostAvailabilityStrategy] a new strategy for one host: an
      #   {ExponentialBackoffHostAvailabilityStrategy} if the properties name it, otherwise a pass-through
      #   {HostAvailabilityStrategy}.
      def create(props)
        return HostAvailabilityStrategy.new unless strategy_name(props).casecmp?(ExponentialBackoffHostAvailabilityStrategy::NAME)

        ExponentialBackoffHostAvailabilityStrategy.new(**settings(props))
      end

      # @param props [Hash, nil] the connection's wrapper properties.
      # @return [Hash] the settings a strategy created from the properties would have. Connections whose settings
      #   are equal can share a strategy.
      def settings(props)
        return {} unless configured?(props)

        {
          max_retries: PropertyDefinition::HOST_AVAILABILITY_STRATEGY_MAX_RETRIES.get_int(props),
          initial_backoff_time_sec: PropertyDefinition::HOST_AVAILABILITY_STRATEGY_INITIAL_BACKOFF_TIME_SEC.get_float(props)
        }
      end

      def strategy_name(props)
        return '' if props.nil?

        PropertyDefinition::DEFAULT_HOST_AVAILABILITY_STRATEGY.get_string(props).to_s.strip
      end
      private_class_method :strategy_name
    end
  end
end
