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

module AwsAdvancedRubyDriverWrapper
  module Plugins
    module Dev
      # Holds the exceptions the Developer Plugin (+dev+) raises, so that tests can check how an
      # application handles errors that are hard to produce on demand, such as network outages.
      # Not intended for production use.
      #
      # The state is shared by the whole process: it applies to every connection that has the +dev+
      # plugin loaded, on any thread, including the connections the wrapper opens in the background,
      # such as the topology and Blue/Green monitors' connections. A queued exception is raised once, by
      # the first call it matches, and then forgotten, so when only a particular attempt or call should
      # fail, use a callback that picks it out. Callbacks can be called from several threads at once,
      # are only consulted while no exception of their kind is queued, and stay in place until they are
      # replaced or {reset}. Call {reset} after each test, so that an exception no call matched does not
      # leak into the next one.
      #
      # Calls are named as the plugin pipeline knows them: +connection.+, +statement.+ or +result.+
      # followed by the driver's method name, such as +connection.query+ for mysql2 and trilogy, or
      # +connection.exec+ for pg (which +query+ is also named as). The +RubyMethod+ constants, such as
      # +RubyMethod::CONNECTION_QUERY+, can be passed instead of a name. The ActiveRecord PostgreSQL
      # adapter runs statements with +connection.async_exec+, +connection.exec_params+ and
      # +connection.exec_prepared+; the MySQL adapters with +connection.query+, and +statement.execute+
      # for a prepared statement.
      #
      # Where the exception is raised depends on where +dev+ is listed in the plugins property: it runs
      # right after the plugin listed before it, so with +failover,dev+ the failover plugin sees the
      # exception and can fail over, and with +dev,failover+ it does not.
      #
      # @example Fail the next connection attempt
      #   ExceptionSimulatorManager.raise_exception_on_next_connect(PG::ConnectionBad.new('simulated'))
      #
      # @example Lose the connection on the next mysql2 query
      #   ExceptionSimulatorManager.raise_exception_on_next_call(
      #     Mysql2::Error.new('Lost connection to MySQL server during query', nil, 2013),
      #     method_name: 'connection.query'
      #   )
      #
      # @example Fail only the statements that mention a table
      #   ExceptionSimulatorManager.method_callback = lambda do |_method_name, *args, **|
      #     PG::ConnectionBad.new('simulated') if args.first.to_s.include?('orders')
      #   end
      module ExceptionSimulatorManager
        # Matches every method that goes through the plugin pipeline.
        ALL_METHODS = '*'

        @mutex = Mutex.new
        @next_connect_exception = nil
        @next_call_exception = nil
        @next_call_method_name = nil
        @connect_callback = nil
        @method_callback = nil

        class << self
          # Raises +exception+ from the next attempt to open a connection, including the connections
          # the wrapper opens itself, for example during failover.
          #
          # @param exception [Exception, Class<Exception>] a class is instantiated with no arguments
          # @raise [ArgumentError] if +exception+ is neither
          def raise_exception_on_next_connect(exception)
            exception = to_exception(exception)
            @mutex.synchronize { @next_connect_exception = exception }
          end

          # Raises +exception+ from the next call to +method_name+ on an open connection, before the
          # call reaches the driver.
          #
          # @param exception [Exception, Class<Exception>] a class is instantiated with no arguments
          # @param method_name [String, MethodInfo] the name the pipeline knows the method by, such as
          #   +connection.query+, or {ALL_METHODS} for whichever call comes next
          # @raise [ArgumentError] if +exception+ is neither, or +method_name+ is empty
          def raise_exception_on_next_call(exception, method_name: ALL_METHODS)
            exception = to_exception(exception)
            raise ArgumentError, 'method_name must not be empty' if method_name.nil? || method_name.to_s.empty?

            @mutex.synchronize do
              @next_call_exception = exception
              @next_call_method_name = method_name.to_s
            end
          end

          # Sets a callback that decides, for every attempt to open a connection, whether to raise.
          # It is called with the host, the driver properties and whether this is the client's
          # initial connection, and returns the exception (or exception class) to raise, or nil or false
          # to let the attempt go on. Return a new exception each time: one raised before keeps the
          # backtrace it was first raised with.
          #
          # @param callback [#call, nil] nil removes the callback
          def connect_callback=(callback)
            validate_callback!(callback)
            @connect_callback = callback
          end

          # Sets a callback that decides, for every call on an open connection, whether to raise. It
          # is called with the method name and the call's arguments, and returns the exception (or
          # exception class) to raise, or nil or false to let the call go on. Return a new exception
          # each time: one raised before keeps the backtrace it was first raised with.
          #
          # @param callback [#call, nil] nil removes the callback
          def method_callback=(callback)
            validate_callback!(callback)
            @method_callback = callback
          end

          # Forgets every queued exception and callback.
          def reset
            @mutex.synchronize do
              @next_connect_exception = nil
              @next_call_exception = nil
              @next_call_method_name = nil
              @connect_callback = nil
              @method_callback = nil
            end
          end

          # @api private
          # @return [Exception, nil] the exception to raise from this connection attempt, if any; a
          #   queued one is consumed
          # @raise [TypeError] if the callback returns something other than an exception, nil or false
          def connect_exception(host_info, driver_props, is_initial_connection)
            queued = @mutex.synchronize do
              exception = @next_connect_exception
              @next_connect_exception = nil
              exception
            end
            return queued unless queued.nil?

            callback = @connect_callback
            callback_result(callback&.call(host_info, driver_props, is_initial_connection), 'connect_callback')
          end

          # @api private
          # @return [Exception, nil] the exception to raise from this call, if any; a queued one is
          #   consumed only by a call it matches
          # @raise [TypeError] if the callback returns something other than an exception, nil or false
          def call_exception(method_name, args, kwargs)
            @mutex.synchronize do
              unless @next_call_exception.nil?
                return nil unless @next_call_method_name == ALL_METHODS || @next_call_method_name == method_name

                exception = @next_call_exception
                @next_call_exception = nil
                @next_call_method_name = nil
                return exception
              end
            end

            callback = @method_callback
            callback_result(callback&.call(method_name, *args, **kwargs), 'method_callback')
          end

          private

          def exception_class?(value)
            value.is_a?(Class) && value <= Exception
          end

          # Instantiates a class here rather than when it is raised, so that one that cannot be built
          # with no arguments fails where it is queued, not in the call under test.
          def to_exception(exception)
            return exception if exception.is_a?(Exception)
            return exception.exception if exception_class?(exception)

            raise ArgumentError, "Expected an Exception or an Exception class, got #{exception.inspect}"
          end

          def callback_result(result, callback_name)
            return nil if result.nil? || result == false
            return result if result.is_a?(Exception)
            return result.exception if exception_class?(result)

            raise TypeError, "The #{callback_name} must return an Exception, an Exception class, nil or false, got #{result.inspect}"
          end

          def validate_callback!(callback)
            return if callback.nil? || callback.respond_to?(:call)

            raise ArgumentError, "Expected a callback that responds to #call, got #{callback.inspect}"
          end
        end
      end
    end
  end
end
