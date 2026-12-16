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

require_relative '../../logging'
require_relative 'exception_simulator_manager'

module AwsAdvancedRubyDriverWrapper
  module Plugins
    module Dev
      # Raises the exceptions queued in {ExceptionSimulatorManager}, so that tests can check how an
      # application handles them. Enabled with the +dev+ plugin code. Not intended for production use.
      #
      # A connection attempt raises before it reaches the plugins after this one, and a call on an
      # open connection raises before it reaches the driver, so neither is made.
      class DeveloperPlugin
        include Logging

        SUBSCRIBED_METHODS = Set['*'].freeze

        def initialize(_service_container, _props); end

        def subscribed_methods
          SUBSCRIBED_METHODS
        end

        def connect(host_info, driver_props, is_initial_connection, pipeline_callable)
          raise_connect_exception_if_set(host_info, driver_props, is_initial_connection)
          pipeline_callable.call
        end

        def internal_connect(host_info, driver_props, _wrapper_props, is_initial_connection, pipeline_callable)
          raise_connect_exception_if_set(host_info, driver_props, is_initial_connection)
          pipeline_callable.call
        end

        def execute(method_name, pipeline_callable, *args, **kwargs)
          exception = ExceptionSimulatorManager.call_exception(method_name, args, kwargs)
          if exception
            logger.debug { "Developer Plugin raising #{exception.class} while executing #{method_name}." }
            raise exception
          end

          pipeline_callable.call
        end

        private

        def raise_connect_exception_if_set(host_info, driver_props, is_initial_connection)
          exception = ExceptionSimulatorManager.connect_exception(host_info, driver_props, is_initial_connection)
          return unless exception

          logger.debug { "Developer Plugin raising #{exception.class} while opening a new connection." }
          raise exception
        end
      end
    end
  end
end
