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

require 'active_record/connection_adapters/postgresql_adapter'
require_relative '../postgresql'
require_relative '../errors'
require_relative 'type_adapter_alias'
require_relative 'aws_connection_handler'
require_relative 'aws_retryable_query_errors'
require_relative 'aws_action_cable_postgresql_support'

module ActiveRecord
  module ConnectionAdapters
    class AwsPostgreSQLAdapter < PostgreSQLAdapter
      include AwsRetryableQueryErrors

      # ActiveRecord uses :username and :database, but the PG gem expects :user and :dbname.
      # The parent adapter translates these in @connection_parameters, but also strips
      # non-PG keys (including wrapper properties) via slice!. Since we rebuild from @config
      # to preserve wrapper properties, we need to redo this translation ourselves.
      AR_TO_PG_KEY_MAP = { username: :user, database: :dbname }.freeze

      # The connection options PG accepts, the same set the parent adapter forwards.
      PG_CONNECTION_KEYS = (PG::Connection.conndefaults_hash.keys + [:requiressl]).to_set.freeze

      def initialize(...)
        # Capture the full config before the parent's initialize strips it
        # down to only PG-recognized keys in @connection_parameters.
        super
        @connection_broken = false
        wrapper_config = @config.compact
        # Remap ActiveRecord key names to PG gem key names.
        AR_TO_PG_KEY_MAP.each { |ar_key, pg_key| wrapper_config[pg_key] = wrapper_config.delete(ar_key) if wrapper_config.key?(ar_key) }
        # Keep only what PG or the wrapper understands. Every other key is an ActiveRecord setting,
        # and PG rejects any connection option it does not recognize.
        @wrapper_config = wrapper_config.select { |key, _| self.class.forwarded_key?(key) }
      end

      # @return [Boolean] whether the config key is passed on to the wrapper connection
      def self.forwarded_key?(key)
        PG_CONNECTION_KEYS.include?(key) ||
          AwsAdvancedRubyDriverWrapper::PropertyDefinition.wrapper_property?(key) ||
          AwsAdvancedRubyDriverWrapper::PropertyDefinition::KNOWN_PREFIXES.any? { |prefix| key.to_s.start_with?(prefix) }
      end

      # Resolve native database types from the wrapped PostgreSQLAdapter, overriding only :datetime.
      # PostgreSQLAdapter builds its type hash from two things: the shared NATIVE_DATABASE_TYPES
      # constant and the per-class datetime_type class_attribute. Delegating to the parent keeps a
      # single source of truth, but the parent reads *its own* datetime_type, so this adapter's
      # datetime_type (e.g. :timestamptz) must be re-applied here or it is silently ignored and
      # t.datetime columns are created as plain timestamp.
      def self.native_database_types
        superclass.native_database_types.merge(datetime: NATIVE_DATABASE_TYPES[datetime_type])
      end

      # SQLSTATEs and FATAL-message signals for an authentication/authorization rejection (invalid
      # password, PAM failure, pg_hba.conf rejection). A failed *connect* usually carries no result, so
      # the message text is the reliable signal and the SQLSTATE is only a bonus when one is present.
      AUTH_REJECTION_SQLSTATES = %w[28P01 28000].freeze
      AUTH_REJECTION_MESSAGE = /password authentication failed|PAM authentication failed|pg_hba\.conf/

      # Note that this config includes wrapper properties.
      #
      # Mirrors the parent PostgreSQLAdapter.new_client so ActiveRecord can tell a missing database
      # (which db:prepare creates) or rejected credentials from other failures.
      def self.new_client(config)
        AwsAdvancedRubyDriverWrapper::WrapperPgConnection.new(**config)
      rescue ::PG::Error => e
        dbname, user, host = config.values_at(:dbname, :user, :host)
        # The postgres maintenance database always exists, so a failure there is not a missing database.
        raise ActiveRecord::ConnectionNotEstablished, e.message if dbname == 'postgres'
        raise ActiveRecord::NoDatabaseError.db_error(dbname) if dbname && e.message.include?(dbname) && !auth_rejection?(e)
        raise ActiveRecord::DatabaseConnectionError.username_error(user) if user && e.message.include?(user)
        raise ActiveRecord::DatabaseConnectionError.hostname_error(host) if host && e.message.include?(host)

        raise ActiveRecord::ConnectionNotEstablished, e.message
      end

      # @return [Boolean] whether the PG error is an authentication/authorization rejection, by SQLSTATE
      #   when the error carries a result and otherwise by its canonical FATAL text.
      def self.auth_rejection?(error)
        sqlstate = error.result&.error_field(PG::PG_DIAG_SQLSTATE)
        AUTH_REJECTION_SQLSTATES.include?(sqlstate) || error.message.match?(AUTH_REJECTION_MESSAGE)
      end
      private_class_method :auth_rejection?

      def connect
        @connection_broken = false
        # Override @connection_parameters with the full config so the parent's
        # call to new_client(@connection_parameters) includes wrapper properties.
        @connection_parameters = @wrapper_config
        super
      end

      def reconnect
        @connection_broken = false
        super
      end

      def active?
        return false if @connection_broken

        super
      rescue AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError,
             AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeSuccessError => e
        # ActiveRecord probes the raw connection here, outside with_raw_connection, so the wrapper's error
        # would skip translate_exception. No statement of the caller's was in flight, so after forgetting the
        # statements prepared on the replaced connection and reconfiguring, the connection is usable on the
        # new one. Callers such as the pool reaper expect a boolean, not an error.
        translate_exception(e, message: e.message, sql: nil, binds: [])
        true
      rescue AwsAdvancedRubyDriverWrapper::Errors::TransactionStateUnknownError => e
        translated = translate_exception(e, message: e.message, sql: nil, binds: [])
        # An ActiveRecord transaction lost with the old connection must reach the caller's transaction block,
        # or the rest of the block would run in autocommit. Without one (the pool reaper and keepalive only
        # see connections whose transactions have ended), answer false so the connection is replaced.
        raise translated if transaction_open?

        false
      rescue AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError,
             AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeExpiredError,
             AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeFailedError => e
        # Translating marks the connection broken; false makes ActiveRecord replace it.
        translate_exception(e, message: e.message, sql: nil, binds: [])
        false
      end

      # ActiveRecord resets the raw connection directly, outside with_raw_connection, so a failover raised
      # by the wrapper would skip translate_exception here, as in active?.
      def reset!
        super
      rescue AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError,
             AwsAdvancedRubyDriverWrapper::Errors::TransactionStateUnknownError,
             AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeSuccessError
        # The wrapper is now connected to a new physical connection; finish the reset there, which also forgets the
        # statements prepared on the replaced connection and resets the transaction state. Nothing is lost:
        # a reset discards the session and rolls back any open transaction anyway.
        begin
          super
        rescue AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError => e
          raise translate_exception(e, message: e.message, sql: nil, binds: [])
        end
      rescue AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError,
             AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeExpiredError,
             AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeFailedError => e
        raise translate_exception(e, message: e.message, sql: nil, binds: [])
      end

      # Used by db:drop, db:reset, db:test:prepare and db:purge. ActiveRecord disconnects its own
      # connections first, but the topology monitor shared by this cluster's connections, and the Blue/Green
      # status providers, keep their own connections to the database, and PostgreSQL refuses to drop a
      # database other sessions are using.
      def drop_database(name)
        raw_connection.stop_topology_monitor
        AwsAdvancedRubyDriverWrapper::Plugins::BlueGreen::BlueGreenPlugin.clean_up_providers
        super
      end

      def translate_exception(exception, message:, sql:, binds:)
        return super unless exception.is_a?(AwsAdvancedRubyDriverWrapper::Errors::AwsError)

        if exception.needs_reconfiguration
          # The wrapper has reconnected this connection object to a new physical connection, where the
          # statements prepared on the old one do not exist. Forget them so they are prepared again.
          clear_cache!(new_connection: true)
          configure_connection
          exception
        elsif exception.connection_broken
          # The wrapper has no usable physical connection behind this connection object.
          @connection_broken = true
          ActiveRecord::ConnectionFailed.new(message, sql:, binds:, connection_pool: @pool)
        else
          exception
        end
      end

      private

      # A broken connection's raw connection may be closed, and ActiveRecord's own check asks it for its
      # transaction status, which raises on a closed connection and skips marking the connection unverified.
      def retryable_query_error?(exception)
        return false if @connection_broken

        super
      end
    end
  end
end

ActiveRecord::ConnectionAdapters.register(
  'aws_postgresql',
  'ActiveRecord::ConnectionAdapters::AwsPostgreSQLAdapter',
  'aws_advanced_ruby_driver_wrapper/active_record/aws_postgresql_adapter'
)
