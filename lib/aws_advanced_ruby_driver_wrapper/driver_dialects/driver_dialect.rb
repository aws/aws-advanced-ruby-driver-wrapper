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

require_relative '../ruby_method'
require_relative '../logging'

module AwsAdvancedRubyDriverWrapper
  module DriverDialects
    module DriverDialect
      include Logging

      COMMON_NETWORK_BOUND_METHODS = Set[
        RubyMethod::CONNECT.name,
        RubyMethod::CONNECTION_CLOSE.name,
        RubyMethod::CONNECTION_RESET.name,
        RubyMethod::CONNECTION_PREPARE.name,
        RubyMethod::STATEMENT_EXECUTE.name,
        RubyMethod::STATEMENT_CLOSE.name
      ].freeze

      DEFAULT_MONITORING_TIMEOUT_SEC = 5

      # @return [String] the name of the Ruby driver gem this dialect drives
      def name
        raise NotImplementedError
      end

      # The database engine the driver talks to, which decides the database dialects that apply.
      # @return [Symbol] +:mysql+ or +:postgresql+
      def database_engine
        raise NotImplementedError
      end

      def connect(host_info, config)
        raise NotImplementedError
      end

      def execute(connection, sql)
        raise NotImplementedError
      end

      def execute_with_params(connection, sql, params)
        raise NotImplementedError
      end

      # Bounds the wrapper-internal queries (#execute, #execute_with_params) that run on +connection+ inside
      # the block to +timeout_sec+ seconds in total. Application queries are never bounded.
      # Only the PostgreSQL dialect can bound a query itself (the other drivers have +read_timeout+), so this
      # yields unchanged by default.
      #
      # @param close_on_timeout [Boolean] true if the wrapper owns +connection+ and may close it on timeout,
      #   false if the application owns it and it must be left open
      # @param timeout_sec [Numeric, nil] the bound; nil or non-positive leaves the block unbounded
      def with_query_timeout(_connection, close_on_timeout:, timeout_sec: nil)
        yield
      end

      # Rewrites +?+ placeholders into the driver's native placeholder syntax.
      # @param sql [String] SQL written with +?+ placeholders
      # @return [String]
      def translate_placeholders(sql)
        raise NotImplementedError
      end

      # Wraps binary data as the bind value the driver needs for a bytea/blob parameter.
      # @param bytes [String] binary data
      # @return [Object] the driver-specific bind value
      def binary_param(bytes)
        raise NotImplementedError
      end

      # Reads a bytea/blob column value back into binary data.
      # @param value [String] the raw column value
      # @return [String] binary data
      def read_binary(value)
        raise NotImplementedError
      end

      # The number of rows an INSERT, UPDATE, or DELETE changed.
      # @param connection [Object] the driver connection
      # @param result [Object] the value the statement returned
      # @return [Integer]
      def affected_rows(connection, result)
        raise NotImplementedError
      end

      # Runs an INSERT and returns the id it generated.
      # @param sql [String] native SQL for the INSERT, without a RETURNING clause
      # @param id_column [String] the generated column to return
      # @return [Integer, nil]
      def insert_returning_id(connection, sql, params, id_column)
        raise NotImplementedError
      end

      # The trailing upsert clause for an INSERT, in the driver's own grammar.
      # @param conflict_columns [Array<String>] the columns whose conflict triggers the update
      # @param update_columns [Array<String>] the columns to overwrite from the incoming row
      # @return [String]
      def upsert_clause(conflict_columns, update_columns)
        raise NotImplementedError
      end

      # The equality operator for the wrapper's own SQL, in the driver's own grammar.
      # @return [String]
      def equals_operator
        raise NotImplementedError
      end

      # A query returning a table's foreign keys as rows with +from_column+, +to_table+, and
      # +to_column+, using +?+ placeholders for the schema and table names.
      # @return [String]
      def foreign_key_query
        raise NotImplementedError
      end

      def ping(connection)
        raise NotImplementedError
      end

      def closed?(connection)
        raise NotImplementedError
      end

      def close_connection(connection)
        raise NotImplementedError
      end

      # Releases a connection inherited from the parent process after a fork, without telling the
      # server: the parent still owns the session. Garbage collection or process exit in the child
      # must not end it.
      def abandon_connection(connection); end

      def sql_state(_exception)
        nil
      end

      # Whether +error+ is this driver's timeout for a wrapper-internal query (see #with_query_timeout).
      # Dialect detection must not read a timeout as "not this dialect": the answer is unknown, so it has to propagate.
      def query_timeout_error?(_error)
        false
      end

      def network_bound_methods
        COMMON_NETWORK_BOUND_METHODS
      end

      def prepare_connect_config(host_info, config)
        raise NotImplementedError
      end

      # Returns the property key the underlying driver expects for the database name.
      # Override in driver-specific dialects where the key differs.
      def database_property_key
        :database
      end

      # Returns the property key the underlying driver expects for the database username.
      # Override in driver-specific dialects where the key differs.
      def user_property_key
        :user
      end

      # Returns the property key the underlying driver expects for the TLS CA certificate file.
      # Used by Blue/Green substitute routing for drivers that overload the host for both the socket
      # address and the TLS server name (mysql2, trilogy): it tells whether TLS is active before
      # deciding to connect by hostname rather than raw IP, avoiding a certificate-name mismatch.
      # Drivers that can pin the socket separately (see #props_pinned_to_ip) do not use this.
      # mysql2 names it +:sslca+ (the default); override where it differs (trilogy uses +:ssl_ca+).
      def tls_ca_property_key
        :sslca
      end

      # Blue/Green substitute routing must connect to a specific instance IP — so a DNS lookup during
      # the switchover window cannot resolve to the old instance — while still presenting the original
      # hostname for TLS certificate verification and IAM token generation. A driver that can pin the
      # socket address separately from the TLS/auth server name returns a copy of +driver_props+ that
      # connects to +ip+ but keeps the hostname for verification; a driver that overloads the host for
      # both returns +nil+, and the routing falls back to the #tls_ca_property_key hostname check.
      # @param driver_props [Hash]
      # @param ip [String] the instance IP to pin the socket to
      # @return [Hash, nil] props pinned to +ip+, or +nil+ when the driver cannot split socket from TLS name
      def props_pinned_to_ip(_driver_props, _ip)
        nil
      end

      # Where this driver reads the timeout that bounds one query from, so a plugin that owns a connection (a monitor)
      # can set it without knowing the driver.
      # @return [Array(Symbol, Symbol), nil] +[:wrapper_props, key]+ or +[:driver_props, key]+, or nil if the driver
      #   has no such timeout
      def query_timeout_property
        nil
      end

      # Applies default socket/connect timeouts to monitoring connection driver props.
      # These ensure that a query or close on a dead connection raises a timeout error
      # rather than hanging indefinitely or segfaulting.
      # Implementations should only apply these properties if the user hasn't already set them.
      # @param driver_props [Hash] the monitoring connection driver props (mutated in place)
      def apply_monitoring_defaults(driver_props)
        # No-op by default; driver-specific dialects override.
      end

      # Returns +true+/+false+ if the driver can report transaction state directly,
      # or +nil+ if it cannot (SQL inference is used as fallback).
      # @param connection [Object]
      # @return [Boolean, nil]
      def reported_in_transaction(_connection)
        nil
      end

      # The server version that decides which versioned /*!80023 ... */ executable comments the server
      # runs, as MySQL numbers it (8.0.39 is 80039). Only MySQL has executable comments.
      # @param connection [Object]
      # @return [Integer, nil] nil when the driver's SQL has no executable comments, or the version
      #   cannot be read
      def executable_comment_version(_connection)
        nil
      end
    end
  end
end
