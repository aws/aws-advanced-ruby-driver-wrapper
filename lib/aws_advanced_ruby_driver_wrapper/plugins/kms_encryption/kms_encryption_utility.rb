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
require_relative '../../property_definition'
require_relative 'audit_logger'
require_relative 'data_key_cache'
require_relative 'encryption_config'
require_relative 'errors'
require_relative 'key_manager'
require_relative 'metadata_manager'
require_relative 'schema_validator'
require_relative 'sql_runner'

module AwsAdvancedRubyDriverWrapper
  module Plugins
    module Encryption
      # Wires up everything the kms_encryption plugin needs and owns its lifecycle.
      #
      # Construction is split in two, because the two halves become available at different times:
      #
      # * Everything that only needs properties (the configuration, the audit logger, the data key
      #   cache, the KMS client) is built up front, so that a misconfiguration is reported when the
      #   connection is opened rather than in the middle of a query.
      # * Everything that needs to talk to the database (the metadata manager and the key manager,
      #   both of which read the +encryption_metadata+ and +key_storage+ tables) is built the first
      #   time a statement could touch an encrypted column, through {#ensure_initialized}. At that
      #   point the connect pipeline has finished, so the plugin can open its own connections.
      #
      # The KMS client is created lazily as well, so that an application that never touches an
      # encrypted column never has to reach KMS.
      class KmsEncryptionUtility
        include Logging

        PLUGIN_NAME = 'KmsEncryptionPlugin'

        # Logged at most once per process, so disabling the metadata cache does not warn on every
        # connection.
        @metadata_cache_warning_logged = false
        @shared_registry = {}
        @shared_registry_lock = Mutex.new
        @metadata_registry = {}
        @metadata_registry_lock = Mutex.new

        # DataKeyCache shared across all KmsEncryptionUtility instances with the same
        # EncryptionConfig in a process. Reference-counted: created on first use, shut down when
        # the last connection releases it.
        # Keyed by EncryptionConfig alone, because data key cache entries are indexed by the
        # SHA-256 of the encrypted data key and cannot collide across databases.
        class SharedResources
          attr_reader :data_key_cache

          def initialize(config)
            @data_key_cache = DataKeyCache.new(
              max_size: config.data_key_cache_max_size,
              ttl_sec: config.data_key_cache_expiration_sec,
              enabled: config.data_key_cache_enabled
            )
            @ref_count = 1
            @lock = Mutex.new
          end

          def retain
            @lock.synchronize { @ref_count += 1 }
          end

          def release
            @lock.synchronize { (@ref_count -= 1) <= 0 }
          end

          def ref_count
            @lock.synchronize { @ref_count }
          end
        end

        # MetadataManager shared across connections to the same database target with the same
        # EncryptionConfig. Keyed by [config, host, port, database, user] so that two databases
        # on the same cluster or two users with different privileges on the metadata schema never
        # share a manager and read each other's column metadata.
        class SharedMetadata
          def initialize
            @metadata_manager = nil
            @ref_count = 1
            @lock = Mutex.new
          end

          def retain
            @lock.synchronize { @ref_count += 1 }
          end

          def release
            @lock.synchronize { (@ref_count -= 1) <= 0 }
          end

          def ref_count
            @lock.synchronize { @ref_count }
          end

          def metadata_manager
            @lock.synchronize { @metadata_manager }
          end

          def install_metadata_manager(metadata_manager)
            @lock.synchronize do
              return false if @metadata_manager

              @metadata_manager = metadata_manager
              true
            end
          end

          # Clears a previously installed MetadataManager only when it is still the same instance.
          # Guards against a race where another manager was installed between a failed start and
          # this rollback.
          def clear_metadata_manager(metadata_manager)
            @lock.synchronize { @metadata_manager = nil if @metadata_manager.equal?(metadata_manager) }
          end
        end

        class << self
          attr_accessor :metadata_cache_warning_logged

          # EncryptionConfig is a Data class (Ruby 3.2+), which provides value-based hash/eql?
          # automatically. The registry relies on that: two configs with identical field values
          # must resolve to the same slot. Any future change that removes Data.define or adds
          # mutable fields must re-examine this.
          def acquire_shared(config)
            @shared_registry_lock.synchronize do
              entry = @shared_registry[config]
              if entry
                entry.retain
                AwsAdvancedRubyDriverWrapper.logger.debug do
                  "Reusing shared #{PLUGIN_NAME} resources (ref_count now #{entry.ref_count})"
                end
              else
                entry = SharedResources.new(config)
                @shared_registry[config] = entry
                AwsAdvancedRubyDriverWrapper.logger.debug { "Created new shared #{PLUGIN_NAME} resources" }
              end
              entry
            end
          end

          def release_shared(config, shared_resources)
            @shared_registry_lock.synchronize do
              should_shutdown = shared_resources.release
              @shared_registry.delete(config) if should_shutdown && @shared_registry[config].equal?(shared_resources)
              should_shutdown
            end
          end

          def acquire_shared_metadata(metadata_key)
            @metadata_registry_lock.synchronize do
              entry = @metadata_registry[metadata_key]
              if entry
                entry.retain
                AwsAdvancedRubyDriverWrapper.logger.debug do
                  "Reusing shared #{PLUGIN_NAME} metadata manager (ref_count now #{entry.ref_count})"
                end
              else
                entry = SharedMetadata.new
                @metadata_registry[metadata_key] = entry
                AwsAdvancedRubyDriverWrapper.logger.debug { "Created new shared #{PLUGIN_NAME} metadata manager" }
              end
              entry
            end
          end

          def release_shared_metadata(metadata_key, shared_metadata)
            @metadata_registry_lock.synchronize do
              should_shutdown = shared_metadata.release
              @metadata_registry.delete(metadata_key) if should_shutdown && @metadata_registry[metadata_key].equal?(shared_metadata)
              should_shutdown
            end
          end

          # Called in a forked child: the inherited threads are dead, so forget the entries
          # without shutting them down and let the child's connections build fresh ones.
          def release_after_fork
            @shared_registry_lock = Mutex.new
            @shared_registry = {}
            @metadata_registry_lock = Mutex.new
            @metadata_registry = {}
            @metadata_cache_warning_logged = false
          end

          # Resets the class-level shared registries. For use in test after-blocks only.
          def reset_shared_registry!
            @shared_registry_lock.synchronize { @shared_registry = {} }
            @metadata_registry_lock.synchronize { @metadata_registry = {} }
          end
        end

        attr_reader :config, :audit_logger

        def data_key_cache
          @shared_resources.data_key_cache
        end

        # @return [MetadataManager, nil] nil until {#ensure_initialized} has run
        def metadata_manager
          @shared_metadata.metadata_manager
        end

        # @param service_container [Services::ServiceContainer]
        # @param props [Concurrent::Map, Hash] the wrapper properties
        # @param kms_client [Aws::KMS::Client, nil] a client to use instead of building one
        # @raise [ArgumentError] if the kms_encryption properties are invalid, or no master keys are allowed
        def initialize(service_container, props, kms_client: nil)
          raise ArgumentError, 'service_container is required' if service_container.nil?

          @service_container = service_container
          @props = props
          @config = EncryptionConfig.from_props(props)
          require_master_key_allow_list!
          @kms_client = kms_client
          @lock = Mutex.new
          @initialized = false
          @closed = false

          @audit_logger = AuditLogger.new(@config.audit_logging_enabled)
          @shared_resources = self.class.acquire_shared(@config)
          begin
            conn_service = service_container.connection_service
            host_info = conn_service.current_host_info
            driver_props = conn_service.driver_props
            dialect = service_container.dialect_service.driver_dialect
            @metadata_key = [
              @config,
              host_info&.host,
              host_info&.port,
              driver_props[dialect.database_property_key] || driver_props[:database],
              driver_props[dialect.user_property_key] || driver_props[:username]
            ].freeze
            @shared_metadata = self.class.acquire_shared_metadata(@metadata_key)
          rescue StandardError
            self.class.release_shared(@config, @shared_resources)
            raise
          end

          logger.debug do
            "Loaded the kms_encryption configuration: region=#{@config.kms_region}, " \
              "schema=#{@config.metadata_schema}, metadata cache=#{@config.metadata_cache_enabled}, " \
              "max retries=#{@config.key_management_max_retries}"
          end

          warn_if_metadata_cache_disabled
        end

        # @return [String] the name the plugin is known by
        def plugin_name
          PLUGIN_NAME
        end

        # @return [Boolean] whether the database backed components have been built
        def initialized?
          @lock.synchronize { @initialized }
        end

        # @return [Boolean] whether {#cleanup} has run
        def closed?
          @lock.synchronize { @closed }
        end

        # Builds the components that need a database connection, the first time one is needed.
        #
        # @return [void]
        # @raise [Errors::MetadataError] if the initial metadata load fails
        # @raise [Errors::EncryptionPluginError] if the components cannot be built
        def ensure_initialized
          return if @lock.synchronize { @initialized || @closed }

          @lock.synchronize do
            next if @initialized || @closed

            build_database_components
            @initialized = true
          end
          nil
        end

        # @return [KeyManager, nil] nil until {#ensure_initialized} has run
        def key_manager
          @lock.synchronize { @key_manager }
        end

        # @return [SqlRunner, nil] nil until {#ensure_initialized} has run
        def sql_runner
          @lock.synchronize { @sql_runner }
        end

        # Checks that the +encryption_metadata+ and +key_storage+ tables look the way the plugin
        # expects. Nothing calls this automatically: it is meant for setup scripts and diagnostics.
        #
        # @return [SchemaValidator::ValidationResult]
        # @raise [Errors::EncryptionPluginError] if the components cannot be built
        def validate_schema
          ensure_initialized
          validator = @lock.synchronize { @schema_validator }
          mm = @shared_metadata.metadata_manager
          raise Errors::EncryptionPluginError, 'The kms_encryption plugin is not initialized' if mm.nil?

          mm.with_connection(operation: 'VALIDATE_SCHEMA') { |connection| validator.validate(connection) }
        end

        # The KMS client, created on first use.
        #
        # @return [Aws::KMS::Client]
        def kms_client
          @lock.synchronize { @kms_client ||= create_kms_client }
        end

        # @return [String] a description of how metadata is being read
        def connection_mode_status
          if initialized?
            'The kms_encryption plugin is reading its metadata over its own short-lived connections'
          else
            'The kms_encryption plugin has not opened a metadata connection yet'
          end
        end

        # Logs the connection mode, for troubleshooting.
        # @return [void]
        def log_current_status
          logger.info("#{PLUGIN_NAME} status report")
          logger.info(connection_mode_status)
          nil
        end

        # Releases this connection's hold on shared resources (metadata refresh, data key cache) —
        # shutting them down only when no other connection shares this EncryptionConfig — and
        # closes the KMS client.
        #
        # @return [void]
        def cleanup
          kms_client = @lock.synchronize do
            return if @closed

            @closed = true
            @initialized = false
            @kms_client
          end

          logger.debug("Cleaning up #{PLUGIN_NAME}")

          if self.class.release_shared_metadata(@metadata_key, @shared_metadata)
            logger.debug("Shutting down shared #{PLUGIN_NAME} metadata manager (last connection to this target)")
            quietly('stop the metadata refresh') { @shared_metadata.metadata_manager&.shutdown }
          end
          if self.class.release_shared(@config, @shared_resources)
            logger.debug("Shutting down shared #{PLUGIN_NAME} resources (last connection)")
            quietly('clear the data key cache') { @shared_resources.data_key_cache.shutdown }
          end
          quietly('close the KMS client') { kms_client.close if kms_client.respond_to?(:close) }

          logger.debug("Finished cleaning up #{PLUGIN_NAME}")
          nil
        end

        private

        def require_master_key_allow_list!
          return if @config.restricts_master_keys?

          raise ArgumentError,
                "#{PropertyDefinition::ENCRYPTION_ALLOWED_MASTER_KEY_ARNS.name} is required: list the KMS master key " \
                'ARNs the kms_encryption plugin may use'
        end

        # Runs under @lock.
        def build_database_components
          @sql_runner = SqlRunner.new(@service_container.dialect_service.driver_dialect)
          @audit_logger.log_connection_parameter_extraction(
            strategy: 'ServiceContainer', connection_type: 'INDEPENDENT_CONNECTION'
          )

          @kms_client ||= create_kms_client
          @key_manager = KeyManager.new(
            kms_client: @kms_client,
            service_container: @service_container,
            sql_runner: @sql_runner,
            config: @config,
            data_key_cache: @shared_resources.data_key_cache,
            audit_logger: @audit_logger
          )

          existing_manager = @shared_metadata.metadata_manager
          if existing_manager.nil?
            metadata_manager = MetadataManager.new(
              service_container: @service_container,
              sql_runner: @sql_runner,
              config: @config,
              audit_logger: @audit_logger
            )
            if @shared_metadata.install_metadata_manager(metadata_manager)
              begin
                metadata_manager.start
              rescue StandardError
                @shared_metadata.clear_metadata_manager(metadata_manager)
                raise
              end
            end
            # Whether we won or lost the CAS, the manager was freshly started — start already
            # refreshed the cache, so no additional refresh is needed.
          elsif @config.metadata_cache_enabled
            # Manager was started by a previous connection. Refresh so this connection sees
            # key_storage.master_key_arn as it stands now (e.g. after a key rotation).
            # Skipped when caching is disabled: every individual lookup already goes to the DB.
            existing_manager.refresh
          end

          @schema_validator = SchemaValidator.new(@config.metadata_schema, @sql_runner)
          logger.debug('The kms_encryption plugin is ready to encrypt and decrypt column values')
        end

        # Warns once per process when the metadata cache is off, since that makes the plugin open a
        # short-lived metadata connection for every statement that touches an encrypted column.
        def warn_if_metadata_cache_disabled
          return if @config.metadata_cache_enabled
          return if self.class.metadata_cache_warning_logged

          self.class.metadata_cache_warning_logged = true
          logger.warn(
            'The kms_encryption metadata cache is disabled (encryption_metadata_cache_enabled=false): the ' \
            'plugin opens a short-lived metadata connection for every statement that touches an encrypted ' \
            'column. Enable it in production and lower encryption_metadata_cache_refresh_interval_sec if ' \
            'you need fresher metadata.'
          )
        end

        def create_kms_client
          ensure_sdk!
          logger.debug { "Creating a KMS client for region #{@config.kms_region}" }

          options = {
            region: @config.kms_region,
            credentials: PropertyDefinition::AWS_CREDENTIALS_PROVIDER.get(@props) ||
                         Aws::CredentialProviderChain.new.resolve
          }
          options[:endpoint] = @config.kms_endpoint unless @config.kms_endpoint.nil?

          Aws::KMS::Client.new(**options)
        end

        def ensure_sdk!
          require 'aws-sdk-kms'
        rescue LoadError
          raise LoadError,
                "The KMS kms_encryption plugin requires 'aws-sdk-kms'. " \
                "Add it to your Gemfile: gem 'aws-sdk-kms'"
        end

        # Cleanup must release everything it can, so one failing step cannot stop the others.
        def quietly(description)
          yield
        rescue StandardError => e
          logger.warn("Failed to #{description} while cleaning up the kms_encryption plugin: #{e.message}")
        end
      end
    end
  end
end
