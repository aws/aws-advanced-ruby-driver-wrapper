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

require_relative 'driver_dialect'

module AwsAdvancedRubyDriverWrapper
  module DriverDialects
    class PgDriverDialect
      include DriverDialect

      QUERY_TIMEOUT_SCOPE_KEY = :aws_advanced_ruby_driver_wrapper_pg_query_timeouts
      private_constant :QUERY_TIMEOUT_SCOPE_KEY

      # Every pg call that talks to the server. A call that is not listed here is handed straight
      # to the driver, bypassing the plugin pipeline.
      #
      # pg gives most of these operations several spellings (+query+ and +async_query+ for +exec+, an
      # +async_+ and a +sync_+ form for many others, a short +lo*+ form for every large object call).
      # One entry covers every spelling of a libpq operation: WrapperPgConnection recognizes which operation a
      # spelling performs and enters the pipeline under that name, then asks the driver for the spelling
      # it was given. Its OPERATIONS table has an entry per name listed here.
      #
      # Not listed, because libpq performs them without talking to the server: enter_pipeline_mode,
      # exit_pipeline_mode, is_busy, setnonblocking, set_single_row_mode, set_chunked_rows_mode, the
      # escaping and quoting calls, and the accessors for connection parameters and type maps.
      NETWORK_BOUND_METHODS = (COMMON_NETWORK_BOUND_METHODS | Set[
        RubyMethod::CONNECTION_EXEC.name,
        RubyMethod::CONNECTION_ASYNC_EXEC.name,
        RubyMethod::CONNECTION_EXEC_PARAMS.name,
        RubyMethod::CONNECTION_EXEC_PREPARED.name,
        RubyMethod::CONNECTION_DESCRIBE_PREPARED.name,
        RubyMethod::CONNECTION_DESCRIBE_PORTAL.name,
        RubyMethod::CONNECTION_TRANSACTION.name,
        RubyMethod::CONNECTION_COPY_DATA.name,
        RubyMethod::CONNECTION_PUT_COPY_DATA.name,
        RubyMethod::CONNECTION_GET_COPY_DATA.name,
        RubyMethod::CONNECTION_PUT_COPY_END.name,
        RubyMethod::CONNECTION_SEND_QUERY.name,
        RubyMethod::CONNECTION_SEND_QUERY_PARAMS.name,
        RubyMethod::CONNECTION_SEND_QUERY_PREPARED.name,
        RubyMethod::CONNECTION_SEND_PREPARE.name,
        RubyMethod::CONNECTION_GET_RESULT.name,
        RubyMethod::CONNECTION_GET_LAST_RESULT.name,
        RubyMethod::CONNECTION_CANCEL.name,
        RubyMethod::CONNECTION_SET_CLIENT_ENCODING.name,
        RubyMethod::CONNECTION_WAIT_FOR_NOTIFY.name,
        RubyMethod::CONNECTION_NOTIFIES.name,
        RubyMethod::CONNECTION_CONSUME_INPUT.name,
        RubyMethod::CONNECTION_FLUSH.name,
        RubyMethod::CONNECTION_LO_OPEN.name,
        RubyMethod::CONNECTION_LO_READ.name,
        RubyMethod::CONNECTION_LO_WRITE.name,
        RubyMethod::CONNECTION_LO_CLOSE.name,
        RubyMethod::CONNECTION_CLOSE_PREPARED.name,
        RubyMethod::CONNECTION_CLOSE_PORTAL.name,
        RubyMethod::CONNECTION_DISCARD_RESULTS.name,
        RubyMethod::CONNECTION_SEND_DESCRIBE_PREPARED.name,
        RubyMethod::CONNECTION_SEND_DESCRIBE_PORTAL.name,
        RubyMethod::CONNECTION_SEND_FLUSH_REQUEST.name,
        RubyMethod::CONNECTION_PIPELINE_SYNC.name,
        RubyMethod::CONNECTION_SEND_PIPELINE_SYNC.name,
        RubyMethod::CONNECTION_BLOCK.name,
        RubyMethod::CONNECTION_RESET_START.name,
        RubyMethod::CONNECTION_RESET_POLL.name,
        RubyMethod::CONNECTION_ENCRYPT_PASSWORD.name,
        RubyMethod::CONNECTION_SET_DEFAULT_ENCODING.name,
        RubyMethod::CONNECTION_INTERNAL_ENCODING_SET.name,
        RubyMethod::CONNECTION_LO_CREAT.name,
        RubyMethod::CONNECTION_LO_CREATE.name,
        RubyMethod::CONNECTION_LO_IMPORT.name,
        RubyMethod::CONNECTION_LO_EXPORT.name,
        RubyMethod::CONNECTION_LO_UNLINK.name,
        RubyMethod::CONNECTION_LO_LSEEK.name,
        RubyMethod::CONNECTION_LO_TELL.name,
        RubyMethod::CONNECTION_LO_TRUNCATE.name
      ]).freeze

      def name
        'pg'
      end

      def database_engine
        :postgresql
      end

      # PG's native key is +:dbname+; +:database+ (Rails convention) is normalised in
      # +prepare_connect_config+.
      def database_property_key
        :dbname
      end

      def connect(host_info, config)
        ::PG::Connection.new(**prepare_connect_config(host_info, config))
      end

      # Bounds the wrapper-internal queries (#execute, #execute_with_params) run on +connection+ inside the
      # block to +timeout_sec+ seconds in total (one deadline per query, not reset as data arrives).
      # libpq has no client-side query timeout, and TCP keepalives or tcp_user_timeout only see the next hop,
      # so a database that stops answering behind a proxy would otherwise block a query indefinitely. The wait
      # is on the socket, so it holds behind such a proxy.
      #
      # The scope is the calling fiber and only +connection+; queries on other connections, and every
      # application query, are unaffected. A +nil+ or non-positive timeout leaves the block unbounded.
      # Nested scopes on the same connection: the innermost wins.
      #
      # @param close_on_timeout [Boolean] true if the wrapper owns +connection+ (a monitor's, or one it has
      #   not handed out yet): on timeout it is abandoned and closed. false if the application owns it:
      #   the error is raised and the connection is left for its owner to close.
      # @raise [PgDriverDialect::QueryTimeoutError] from a bounded query that gets no reply in time
      def with_query_timeout(connection, close_on_timeout:, timeout_sec: nil)
        timeout = timeout_sec.to_f
        return yield unless timeout.positive?

        scopes = (Thread.current[QUERY_TIMEOUT_SCOPE_KEY] ||= {}.compare_by_identity)
        had_previous = scopes.key?(connection)
        previous = scopes[connection]
        scopes[connection] = [timeout, close_on_timeout]
        begin
          yield
        ensure
          if had_previous
            scopes[connection] = previous
          else
            scopes.delete(connection)
          end
        end
      end

      def execute(connection, sql)
        timeout, close_on_timeout = query_timeout_for(connection)
        return connection.exec(sql) unless timeout

        await_result(connection, timeout, close_on_timeout) { connection.send_query(sql) }
      end

      def execute_with_params(connection, sql, params)
        timeout, close_on_timeout = query_timeout_for(connection)
        return connection.exec_params(sql, params) unless timeout

        await_result(connection, timeout, close_on_timeout) { connection.send_query_params(sql, params) }
      end

      # pg uses numbered +$1+, +$2+ ... placeholders.
      def translate_placeholders(sql)
        index = 0
        sql.gsub('?') do
          index += 1
          "$#{index}"
        end
      end

      # pg binds a bytea parameter as a value tagged with binary format 1.
      def binary_param(bytes)
        { value: bytes, format: 1 }
      end

      # pg hands back a bytea column in its hex (or older octal) text format.
      def read_binary(value)
        ::PG::Connection.unescape_bytea(value)
      end

      # pg reports the affected row count on the result.
      def affected_rows(_connection, result)
        result.respond_to?(:cmd_tuples) ? result.cmd_tuples.to_i : 0
      end

      # pg returns the generated id with a RETURNING clause.
      def insert_returning_id(connection, sql, params, id_column)
        row = execute_with_params(connection, "#{sql} RETURNING #{id_column}", params)&.first
        row && row[id_column].to_i
      end

      # pg upserts with ON CONFLICT ... DO UPDATE, reading the incoming row from EXCLUDED.
      def upsert_clause(conflict_columns, update_columns)
        assignments = update_columns.map { |column| "#{column} = EXCLUDED.#{column}" }.join(', ')
        "ON CONFLICT (#{conflict_columns.join(', ')}) DO UPDATE SET #{assignments}"
      end

      # pg resolves an unqualified operator through the search_path, where a user-defined operator
      # with a closer type match would be chosen over the built-in one, so pin it to pg_catalog.
      def equals_operator
        'OPERATOR(pg_catalog.=)'
      end

      def foreign_key_query
        eq = equals_operator
        'SELECT kcu.column_name AS from_column, ccu.table_name AS to_table, ccu.column_name AS to_column ' \
          'FROM information_schema.table_constraints tc ' \
          'JOIN information_schema.key_column_usage kcu ' \
          "ON tc.constraint_name #{eq} kcu.constraint_name AND tc.table_schema #{eq} kcu.table_schema " \
          'JOIN information_schema.constraint_column_usage ccu ' \
          "ON tc.constraint_name #{eq} ccu.constraint_name AND tc.table_schema #{eq} ccu.table_schema " \
          "WHERE tc.constraint_type #{eq} 'FOREIGN KEY' AND tc.table_schema #{eq} $1 AND tc.table_name #{eq} $2"
      end

      def closed?(connection)
        connection.finished? || connection.status != ::PG::CONNECTION_OK
      end

      def close_connection(connection)
        return if connection.nil? || connection.finished?

        connection.close
      rescue StandardError => e
        logger.error("Failed to close PostgreSQL connection: #{e.message}")
      end

      # Points the socket at /dev/null, so the Terminate message libpq sends when the connection
      # is finished or collected never reaches the server.
      def abandon_connection(connection)
        return if connection.nil? || connection.finished?

        connection.socket_io.reopen(IO::NULL)
      rescue StandardError => e
        logger.debug("Failed to abandon PostgreSQL connection: #{e.message}")
      end

      def sql_state(exception)
        return nil unless exception.is_a?(::PG::Error) && exception.result

        exception.result.error_field(::PG::PG_DIAG_SQLSTATE)
      end

      # The error class is loaded on demand (it needs the pg gem), so check that it is defined before using it.
      def query_timeout_error?(error)
        defined?(QueryTimeoutError) == 'constant' && error.is_a?(QueryTimeoutError)
      end

      def network_bound_methods
        NETWORK_BOUND_METHODS
      end

      # libpq separates the socket target (+hostaddr+) from the TLS/IAM server name (+host+), so a pg
      # connection can be pinned to a specific instance IP while still verifying the certificate
      # against - and generating an IAM token for - the original hostname. Blue/Green substitute
      # routing uses this so a pinned connection reaches the intended instance regardless of what DNS
      # resolves to mid-switchover, and still passes +verify-full+ whatever the CA source - instead of
      # connecting to a raw IP (certificate-name mismatch) or falling back to the hostname (DNS risk).
      def props_pinned_to_ip(driver_props, ip)
        driver_props.dup.tap { |props| props[:hostaddr] = ip }
      end

      def prepare_connect_config(host_info, config)
        cfg = {}
        config.each { |k, v| cfg[k] = v }
        cfg[:host] = host_info.host if host_info.host_specified?
        cfg[:port] = host_info.port if host_info.port_specified?
        cfg[:dbname] = cfg.delete(:database) if !cfg.key?(:dbname) && cfg.key?(:database)
        cfg
      end

      def apply_monitoring_defaults(driver_props)
        driver_props[:connect_timeout] ||= DEFAULT_MONITORING_TIMEOUT_SEC
      end

      # libpq has no client-side query timeout, so the wrapper bounds its own queries (see #with_query_timeout).
      def query_timeout_property
        %i[wrapper_props pg_query_timeout_sec]
      end

      # The [timeout_sec, close_on_timeout] in force for +connection+ on this fiber, or nil.
      def query_timeout_for(connection)
        Thread.current[QUERY_TIMEOUT_SCOPE_KEY]&.[](connection)
      end

      # Sends a query and waits for its results, giving up when the whole result has not arrived within +timeout+ seconds.
      # On timeout a query is still pending on the connection, so it cannot be reused; it is abandoned and
      # closed when +close_on_timeout+, and left alone otherwise.
      # @raise [PgDriverDialect::QueryTimeoutError] on timeout
      def await_result(connection, timeout, close_on_timeout)
        yield
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        last = nil
        loop do
          while connection.is_busy
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            unless remaining.positive? && connection.socket_io.wait_readable(remaining)
              last&.clear
              logger.info(
                "Wrapper query timed out after #{timeout}s on #{describe_connection(connection)}; " \
                "#{close_on_timeout ? 'closing the connection' : 'leaving the connection open for its owner'}."
              )
              if close_on_timeout
                abandon_connection(connection)
                close_connection(connection)
              end
              # A no-op once loaded; kept for callers that use the dialect without the postgresql entry point.
              require_relative 'pg_query_timeout_error'
              raise QueryTimeoutError, timeout
            end
            connection.consume_input
          end
          result = connection.get_result
          break if result.nil?

          last&.clear
          last = result
        end
        last&.check
        last
      end

      def describe_connection(connection)
        "#{connection.host}:#{connection.port}"
      rescue StandardError
        'an unknown host'
      end

      # PG reads transaction state directly from the connection.
      # Returns nil for PQTRANS_UNKNOWN (broken) and PQTRANS_ACTIVE (command in flight)
      # so SessionStateService falls back to SQL inference.
      def reported_in_transaction(connection)
        case connection.transaction_status
        when ::PG::PQTRANS_INTRANS, ::PG::PQTRANS_INERROR then true
        when ::PG::PQTRANS_IDLE then false
        end
      rescue ::PG::ConnectionBad
        false
      end
    end
  end
end
