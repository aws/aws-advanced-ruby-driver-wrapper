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

require_relative 'aws_advanced_ruby_driver_wrapper/version'
require_relative 'aws_advanced_ruby_driver_wrapper/custom_configuration'
require_relative 'aws_advanced_ruby_driver_wrapper/property_definition'
require_relative 'aws_advanced_ruby_driver_wrapper/logging'
# Error classes are loaded up front so they can be named before any connection is opened, for
# example in a Rails `rescue_from` or ActiveJob `retry_on`, which are evaluated at class load.
require_relative 'aws_advanced_ruby_driver_wrapper/errors'
require_relative 'aws_advanced_ruby_driver_wrapper/plugins/kms_encryption/errors'
require_relative 'aws_advanced_ruby_driver_wrapper/utils/rds_utils'
require_relative 'aws_advanced_ruby_driver_wrapper/utils/connection_config'
require_relative 'aws_advanced_ruby_driver_wrapper/utils/connection_config_parser'
require_relative 'aws_advanced_ruby_driver_wrapper/monitoring/monitor_state'
require_relative 'aws_advanced_ruby_driver_wrapper/monitoring/monitor'
require_relative 'aws_advanced_ruby_driver_wrapper/plugins/blue_green/blue_green_plugin'

module AwsAdvancedRubyDriverWrapper
  @config = Configuration.new

  # Direct-driver connection classes are autoloaded so requiring this file alone is enough to use them:
  # referencing any of them loads its driver-specific file on demand. Loading stays lazy - a client
  # for one driver never loads another driver's code, and the underlying 'pg'/'mysql2'/'trilogy' gem is only
  # required when a connection is actually opened.
  autoload :WrapperPgConnection, 'aws_advanced_ruby_driver_wrapper/postgresql'
  autoload :WrapperMysql2Client, 'aws_advanced_ruby_driver_wrapper/mysql'
  autoload :WrapperTrilogyClient, 'aws_advanced_ruby_driver_wrapper/trilogy'

  # Other public entry points are autoloaded for the same reason, so they work from code that runs
  # before any connection is opened, such as a Rails initializer or a setup script.
  module Services
    autoload :HostService, 'aws_advanced_ruby_driver_wrapper/services/host_service'
    autoload :PluginManager, 'aws_advanced_ruby_driver_wrapper/services/plugin_manager'
  end

  module Plugins
    autoload :ConnectTimePlugin, 'aws_advanced_ruby_driver_wrapper/plugins/connect_time_plugin'
    autoload :ExecuteTimePlugin, 'aws_advanced_ruby_driver_wrapper/plugins/execute_time_plugin'

    module Encryption
      autoload :EncryptionConfig, 'aws_advanced_ruby_driver_wrapper/plugins/kms_encryption/encryption_config'
      autoload :KeyManagementUtility, 'aws_advanced_ruby_driver_wrapper/plugins/kms_encryption/key_management_utility'
    end

    module Dev
      autoload :ExceptionSimulator, 'aws_advanced_ruby_driver_wrapper/plugins/dev/exception_simulator'
    end
  end

  class << self
    attr_reader :config
  end

  # Gracefully tears down all background resources. Invoked by the at_exit hook. Safe to call more
  # than once.
  def self.shutdown(grace_period_sec: 10)
    Plugins::BlueGreen::BlueGreenPlugin.clean_up_providers
    release_resources(grace_period_sec: grace_period_sec)
  end

  def self.clear_caches
    require_relative 'aws_advanced_ruby_driver_wrapper/services/service_utility'
    require_relative 'aws_advanced_ruby_driver_wrapper/services/host_service'
    Services::CoreServices.storage_service.clear_all
    Utils::RdsUtils.clear_cache
    Services::DialectService.known_endpoint_dialects.clear
    Services::HostService.clear_id_cache
    Services::HostService.clear_availability_caches
    Host::RoundRobinHostSelector.clear_cache
    Host::HostWeightPairs.clear_checked_values
    Host::FastestResponseSelector.clear_cache
    Plugins::FailoverPlugin::MISSING_PATTERN_WARNED_HOSTS.clear if defined?(Plugins::FailoverPlugin)
  end

  # Runs in a forked child (see ForkHook). Only the forking thread survives a fork, so every background
  # thread is gone and the inherited monitors look alive but never refresh. The monitors and Blue/Green
  # providers are forgotten without closing their connections, which the parent still uses, Secrets
  # Manager fetches that were in flight are forgotten, and the shared services restart their threads.
  # Cached data such as topology stays valid and is kept. Response time measurements are not kept, since the
  # monitors that took them are gone.
  def self.after_fork
    Plugins::BlueGreen::BlueGreenPlugin.release_providers_after_fork
    Plugins::SecretsManagerPlugin.release_pending_refreshes_after_fork if defined?(Plugins::SecretsManagerPlugin)
    Plugins::Encryption::KmsEncryptionUtility.release_after_fork if defined?(Plugins::Encryption::KmsEncryptionUtility)
    Host::FastestResponseSelector.release_after_fork if defined?(Host::FastestResponseSelector)
    return unless defined?(Services::CoreServices)

    Services::CoreServices.monitor_service.restart_after_fork
    Services::CoreServices.event_publisher.restart_after_fork
    Services::CoreServices.storage_service.restart_after_fork
  end

  # Process._fork is the single entry point for Kernel#fork, Process.fork and IO.popen('-'), so
  # hooking it covers every way an application server or job runner forks a worker. An error in the
  # child is logged rather than raised: raising here would fail the application's own fork call.
  module ForkHook
    def _fork
      pid = super
      if pid.zero?
        begin
          AwsAdvancedRubyDriverWrapper.after_fork
        rescue StandardError => e
          AwsAdvancedRubyDriverWrapper.logger.error("Failed to reset the wrapper's background services after fork: #{e.message}")
        end
      end
      pid
    end
  end

  def self.release_resources(grace_period_sec: 5)
    require_relative 'aws_advanced_ruby_driver_wrapper/services/service_utility'
    Services::CoreServices.monitor_service.shutdown(grace_period: grace_period_sec)
    Services::CoreServices.event_publisher.release_resources
    clear_caches
  end

  MINIMUM_ACTIVE_RECORD_VERSION = Gem::Version.new('7.2')
  private_constant :MINIMUM_ACTIVE_RECORD_VERSION

  # Registers the aws_* adapters with ActiveRecord. Called from the ActiveRecord load hook below.
  # ActiveRecord::ConnectionAdapters.register only exists from ActiveRecord 7.2, so an older
  # ActiveRecord is rejected with a LoadError that names the installed version. The gem declares
  # no ActiveRecord dependency because it also works without ActiveRecord, so Bundler cannot
  # enforce the minimum version.
  #
  # @api private
  def self.register_active_record_adapters
    check_active_record_version

    require_relative 'aws_advanced_ruby_driver_wrapper/active_record/type_adapter_alias'

    ActiveRecord::ConnectionAdapters.register(
      'aws_postgresql',
      'ActiveRecord::ConnectionAdapters::AwsPostgreSQLAdapter',
      'aws_advanced_ruby_driver_wrapper/active_record/aws_postgresql_adapter'
    )

    ActiveRecord::ConnectionAdapters.register(
      'aws_mysql2',
      'ActiveRecord::ConnectionAdapters::AwsMysql2Adapter',
      'aws_advanced_ruby_driver_wrapper/active_record/aws_mysql2_adapter'
    )

    ActiveRecord::ConnectionAdapters.register(
      'aws_trilogy',
      'ActiveRecord::ConnectionAdapters::AwsTrilogyAdapter',
      'aws_advanced_ruby_driver_wrapper/active_record/aws_trilogy_adapter'
    )
  end

  # Raises a LoadError when the loaded ActiveRecord is older than MINIMUM_ACTIVE_RECORD_VERSION.
  # Prereleases of a supported version, such as 7.2.0.beta1, are accepted.
  #
  # @api private
  def self.check_active_record_version
    version = ActiveRecord.version
    return if version.release >= MINIMUM_ACTIVE_RECORD_VERSION

    raise LoadError,
          "aws_advanced_ruby_driver_wrapper requires ActiveRecord #{MINIMUM_ACTIVE_RECORD_VERSION} or later, " \
          "but ActiveRecord #{version} is loaded. Upgrade ActiveRecord (Rails) to " \
          "#{MINIMUM_ACTIVE_RECORD_VERSION} or later."
  end
end

# Tear down background resources when the process exits. at_exit hooks also run when the process is
# ended by INT or TERM under Ruby's default handlers, so the gem deliberately installs no signal
# handlers of its own: doing so would replace the application's handlers and change its exit status.
at_exit { AwsAdvancedRubyDriverWrapper.shutdown }

Process.singleton_class.prepend(AwsAdvancedRubyDriverWrapper::ForkHook)

# Register adapters with ActiveRecord via a lazy-load hook so the require order between this file and
# ActiveRecord does not matter. The block runs the first time ActiveRecord::Base is referenced, whether
# ActiveRecord is loaded before or after this file. The register call is itself lazy — each adapter file
# is only loaded when a connection using that adapter is first established, so users of a single adapter
# never load the other.
begin
  require 'active_support/lazy_load_hooks'
rescue LoadError
  # ActiveSupport is absent (raw-driver-only usage with no ActiveRecord); there is nothing to register.
end

if defined?(ActiveSupport) && ActiveSupport.respond_to?(:on_load)
  ActiveSupport.on_load(:active_record) { AwsAdvancedRubyDriverWrapper.register_active_record_adapters }
end

require_relative 'aws_advanced_ruby_driver_wrapper/active_record/type_adapter_alias' if defined?(ActiveRecord)
