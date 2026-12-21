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

require_relative '../spec_helper'
require 'aws_advanced_ruby_driver_wrapper/services/plugin_manager'
require 'aws_advanced_ruby_driver_wrapper/services/service_container'
require 'aws_advanced_ruby_driver_wrapper/plugins/default_plugin'
require 'aws_advanced_ruby_driver_wrapper/plugins/failover_plugin'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/errors'
require 'aws_advanced_ruby_driver_wrapper/utils/connection_config'

# Test plugin helpers that track calls in an array to verify plugin pipeline ordering.
module TestPlugins
  # Base test plugin. Subscribes to all methods ('*'). Records events before/after target function call.
  class TestPlugin
    attr_reader :subscribed_methods

    def initialize(calls, connection = nil)
      @calls = calls
      @connection = connection
      @subscribed_methods = Set['*']
    end

    def connect(_host_info, _props, _is_initial_connection, pipeline_callable)
      @calls << "#{self.class.name.split('::').last}:before connect"
      result = @connection || pipeline_callable.call
      @calls << "#{self.class.name.split('::').last}:after connect"
      result
    end

    def execute(_target_method_name, pipeline_callable, *_args, **_options)
      @calls << "#{self.class.name.split('::').last}:before execute"
      result = pipeline_callable.call
      @calls << "#{self.class.name.split('::').last}:after execute"
      result
    end
  end

  # Subscribes to all methods. Identical to TestPlugin.
  class TestPluginOne < TestPlugin; end

  # Subscribes only to 'test_call_a' and 'test_call_b'.
  class TestPluginTwo < TestPlugin
    def initialize(calls, connection = nil)
      super
      @subscribed_methods = Set['test_call_a', 'test_call_b']
    end
  end

  # Subscribes to 'test_call_a' and 'connect'.
  class TestPluginThree < TestPlugin
    def initialize(calls, connection = nil)
      super
      @subscribed_methods = Set['test_call_a', 'connect']
    end
  end

  # Subscribes to all methods. Stands in for the last plugin of the pipeline, which is the only one
  # whose pipeline callable is the target driver method: it hands the arguments and the block it was
  # given straight to it, the way the default plugin does.
  class TestPluginCallsTarget < TestPlugin
    def execute(_target_method_name, target_callable, ...)
      target_callable.call(...)
    end
  end

  # Subscribes to all methods. Reads the call context the manager published, and can replace the
  # arguments or the block that the plugins after it, and the target method, are called with.
  class TestPluginReadsContext < TestPlugin
    attr_accessor :manager
    attr_reader :seen_sql, :seen_args

    def initialize(calls, new_args: nil, new_block: nil)
      super(calls)
      @new_args = new_args
      @new_block = new_block
    end

    def execute(_target_method_name, pipeline_callable, *args, **_options)
      context = @manager.current_call_context
      @seen_sql = context&.sql
      @seen_args = args
      context.args = @new_args unless @new_args.nil?
      context.block = @new_block unless @new_block.nil?

      pipeline_callable.call
    end
  end

  # Subscribes to all methods. Raises an error either before or after calling next.
  class TestPluginRaisesError < TestPlugin
    def initialize(calls, throw_before_call = true)
      super(calls)
      @throw_before_call = throw_before_call
    end

    def connect(_host_info, _props, _is_initial_connection, pipeline_callable)
      @calls << "#{self.class.name.split('::').last}:before connect"
      raise AwsAdvancedRubyDriverWrapper::Errors::AwsError, 'test error' if @throw_before_call

      pipeline_callable.call
      @calls << "#{self.class.name.split('::').last}:after connect"
      raise AwsAdvancedRubyDriverWrapper::Errors::AwsError, 'test error'
    end

    def execute(_target_method_name, pipeline_callable, *_args, **_options)
      @calls << "#{self.class.name.split('::').last}:before execute"
      raise AwsAdvancedRubyDriverWrapper::Errors::AwsError, 'test error' if @throw_before_call

      pipeline_callable.call
      @calls << "#{self.class.name.split('::').last}:after execute"
      raise AwsAdvancedRubyDriverWrapper::Errors::AwsError, 'test error'
    end
  end
end

RSpec.describe AwsAdvancedRubyDriverWrapper::Services::PluginManager do
  # Helper to build a PluginManager with directly injected plugins (bypassing factory loading).
  def build_manager_with_plugins(plugins)
    manager = AwsAdvancedRubyDriverWrapper::Services::PluginManager.allocate
    manager.instance_variable_set(:@plugins, plugins)
    manager.instance_variable_set(:@pipeline_cache, {})
    manager.instance_variable_set(:@telemetry_factory, AwsAdvancedRubyDriverWrapper::Utils::Telemetry::NullTelemetryFactory::INSTANCE)
    manager
  end

  describe '#execute' do
    context 'when all three plugins subscribe to the method (test_call_a)' do
      it 'calls all plugins in correct before/after order' do
        calls = []
        plugins = [
          TestPlugins::TestPluginOne.new(calls),
          TestPlugins::TestPluginTwo.new(calls),
          TestPlugins::TestPluginThree.new(calls)
        ]
        manager = build_manager_with_plugins(plugins)

        result = manager.execute('test_call_a', nil, lambda {
          calls << 'target_call'
          'result_value'
        })

        expect(result).to eq('result_value')
        expect(calls).to eq([
                              'TestPluginOne:before execute',
                              'TestPluginTwo:before execute',
                              'TestPluginThree:before execute',
                              'target_call',
                              'TestPluginThree:after execute',
                              'TestPluginTwo:after execute',
                              'TestPluginOne:after execute'
                            ])
      end
    end

    context 'when only two plugins subscribe to the method (test_call_b)' do
      it 'skips unsubscribed plugins' do
        calls = []
        plugins = [
          TestPlugins::TestPluginOne.new(calls),
          TestPlugins::TestPluginTwo.new(calls),
          TestPlugins::TestPluginThree.new(calls)
        ]
        manager = build_manager_with_plugins(plugins)

        result = manager.execute('test_call_b', nil, lambda {
          calls << 'target_call'
          'result_value'
        })

        expect(result).to eq('result_value')
        expect(calls).to eq([
                              'TestPluginOne:before execute',
                              'TestPluginTwo:before execute',
                              'target_call',
                              'TestPluginTwo:after execute',
                              'TestPluginOne:after execute'
                            ])
      end
    end

    context 'when only one plugin subscribes to the method (test_call_c)' do
      it 'only calls the subscribed plugin' do
        calls = []
        plugins = [
          TestPlugins::TestPluginOne.new(calls),
          TestPlugins::TestPluginTwo.new(calls),
          TestPlugins::TestPluginThree.new(calls)
        ]
        manager = build_manager_with_plugins(plugins)

        result = manager.execute('test_call_c', nil, lambda {
          calls << 'target_call'
          'result_value'
        })

        expect(result).to eq('result_value')
        expect(calls).to eq([
                              'TestPluginOne:before execute',
                              'target_call',
                              'TestPluginOne:after execute'
                            ])
      end
    end
  end

  describe '#current_call_context' do
    # Builds a manager whose pipeline ends in a plugin that calls the target with what it was given,
    # so that what a plugin changed about the call can be seen at the target.
    def build_manager_with_context_plugin(context_plugin)
      manager = build_manager_with_plugins([context_plugin, TestPlugins::TestPluginCallsTarget.new([])])
      context_plugin.manager = manager
      manager
    end

    it 'is nil outside of a call' do
      manager = build_manager_with_plugins([TestPlugins::TestPluginOne.new([])])

      expect(manager.current_call_context).to be_nil
      expect(manager.current_sql).to be_nil
    end

    # A result method has no SQL among its arguments, and a prepared statement only carries the name
    # it was prepared under, so the caller states the SQL separately.
    it 'publishes the SQL the call originated from' do
      context_plugin = TestPlugins::TestPluginReadsContext.new([])
      manager = build_manager_with_context_plugin(context_plugin)

      manager.execute('test_call_a', nil, ->(*) {}, 0, sql: 'SELECT ssn FROM users')

      expect(context_plugin.seen_sql).to eq('SELECT ssn FROM users')
    end

    # The driver is sent the SQL in whatever encoding the application wrote it in, but a plugin that
    # inspects it reads it with UTF-8 patterns and parsers.
    it 'publishes SQL that is not UTF-8 as UTF-8' do
      context_plugin = TestPlugins::TestPluginReadsContext.new([])
      manager = build_manager_with_context_plugin(context_plugin)
      sql = "SELECT 'grün'".encode('UTF-16LE')
      received = nil

      manager.execute('test_call_a', nil, ->(*args) { received = args }, sql, sql: sql)

      expect(context_plugin.seen_sql).to eq("SELECT 'grün'")
      expect(received.first).to equal(sql)
    end

    it 'has no SQL when the caller did not say what it was' do
      context_plugin = TestPlugins::TestPluginReadsContext.new([])
      manager = build_manager_with_context_plugin(context_plugin)

      manager.execute('test_call_a', nil, -> {})

      expect(context_plugin.seen_sql).to be_nil
    end

    it 'does not pass the SQL to the target method as an argument' do
      received = nil
      manager = build_manager_with_plugins([TestPlugins::TestPluginCallsTarget.new([])])

      manager.execute('test_call_a', nil, lambda { |*args, **kwargs|
        received = [args, kwargs]
      }, 'SELECT $1', ['Jo'], sql: 'SELECT $1')

      expect(received).to eq([['SELECT $1', ['Jo']], {}])
    end

    # This is how the kms_encryption plugin substitutes an encrypted bind parameter without touching the
    # array the application passed.
    it 'lets a plugin replace the arguments the target method is called with' do
      context_plugin = TestPlugins::TestPluginReadsContext.new([], new_args: ['SELECT $1', ['encrypted']])
      manager = build_manager_with_context_plugin(context_plugin)
      received = nil

      manager.execute('test_call_a', nil, ->(*args) { received = args }, 'SELECT $1', ['Jo'])

      expect(context_plugin.seen_args).to eq(['SELECT $1', ['Jo']])
      expect(received).to eq(['SELECT $1', ['encrypted']])
    end

    it 'passes the replaced arguments to the plugins after the one that replaced them' do
      first = TestPlugins::TestPluginReadsContext.new([], new_args: %w[replaced])
      second = TestPlugins::TestPluginReadsContext.new([])
      manager = build_manager_with_plugins([first, second, TestPlugins::TestPluginCallsTarget.new([])])
      first.manager = manager
      second.manager = manager

      manager.execute('test_call_a', nil, ->(*) {}, 'original')

      expect(second.seen_args).to eq(%w[replaced])
    end

    # A result method yields its rows rather than returning them, so decrypting them means
    # replacing the block the driver is called with.
    it 'lets a plugin replace the block the target method is called with' do
      yielded = []
      context_plugin = TestPlugins::TestPluginReadsContext.new([], new_block: ->(row) { yielded << "wrapped:#{row}" })
      manager = build_manager_with_context_plugin(context_plugin)

      manager.execute('test_call_a', nil, ->(&block) { block.call('row') }) { |row| yielded << row }

      expect(yielded).to eq(['wrapped:row'])
    end

    # Reading a result runs inside the call that produced it, and neither call may see the other's
    # SQL.
    it 'restores the context of the outer call when a nested call returns' do
      manager = build_manager_with_plugins([TestPlugins::TestPluginOne.new([])])
      inner_sql = nil
      outer_sql = nil

      manager.execute('test_call_a', nil, lambda {
        manager.execute('test_call_a', nil, -> { inner_sql = manager.current_sql }, sql: 'SELECT 2')
        outer_sql = manager.current_sql
      }, sql: 'SELECT 1')

      expect(inner_sql).to eq('SELECT 2')
      expect(outer_sql).to eq('SELECT 1')
      expect(manager.current_call_context).to be_nil
    end

    it 'clears the context when the call raises' do
      manager = build_manager_with_plugins([TestPlugins::TestPluginOne.new([])])

      expect do
        manager.execute('test_call_a', nil, -> { raise AwsAdvancedRubyDriverWrapper::Errors::AwsError, 'test error' },
                        sql: 'SELECT 1')
      end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError)

      expect(manager.current_call_context).to be_nil
    end

    # The context belongs to the thread that is making the call, so a connection used from another
    # thread cannot read its SQL.
    it 'is not visible to another thread' do
      manager = build_manager_with_plugins([TestPlugins::TestPluginOne.new([])])
      other_thread_sql = :not_set

      manager.execute('test_call_a', nil, lambda {
        other_thread_sql = Thread.new { manager.current_sql }.value
      }, sql: 'SELECT 1')

      expect(other_thread_sql).to be_nil
    end
  end

  describe '#connect' do
    it 'calls subscribed plugins in correct order and returns the connection' do
      calls = []
      mock_conn = double('Connection')
      plugins = [
        TestPlugins::TestPluginOne.new(calls),
        TestPlugins::TestPluginTwo.new(calls),
        TestPlugins::TestPluginThree.new(calls, mock_conn)
      ]
      manager = build_manager_with_plugins(plugins)

      host_info = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'localhost')
      result = manager.connect(host_info, nil, true)

      expect(result).to eq(mock_conn)
      expect(calls).to eq([
                            'TestPluginOne:before connect',
                            'TestPluginThree:before connect',
                            'TestPluginThree:after connect',
                            'TestPluginOne:after connect'
                          ])
    end

    it 'skips the specified plugin when plugin_to_skip is provided' do
      calls = []
      mock_conn = double('Connection')
      plugin_one = TestPlugins::TestPluginOne.new(calls)
      plugins = [
        plugin_one,
        TestPlugins::TestPluginTwo.new(calls),
        TestPlugins::TestPluginThree.new(calls, mock_conn)
      ]
      manager = build_manager_with_plugins(plugins)

      host_info = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'localhost')
      result = manager.connect(host_info, nil, true, plugin_to_skip: plugin_one)

      expect(result).to eq(mock_conn)
      expect(calls).to eq([
                            'TestPluginThree:before connect',
                            'TestPluginThree:after connect'
                          ])
    end
  end

  describe '#connect with exceptions' do
    context 'when a plugin raises an error before calling next' do
      it 'propagates the error and stops the pipeline' do
        calls = []
        plugins = [
          TestPlugins::TestPluginOne.new(calls),
          TestPlugins::TestPluginTwo.new(calls),
          TestPlugins::TestPluginRaisesError.new(calls, true),
          TestPlugins::TestPluginThree.new(calls)
        ]
        manager = build_manager_with_plugins(plugins)

        host_info = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'localhost')
        expect { manager.connect(host_info, nil, true) }.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError)

        expect(calls).to eq([
                              'TestPluginOne:before connect',
                              'TestPluginRaisesError:before connect'
                            ])
      end
    end

    context 'when a plugin raises an error after calling next' do
      it 'propagates the error after downstream plugins complete' do
        calls = []
        plugins = [
          TestPlugins::TestPluginOne.new(calls),
          TestPlugins::TestPluginTwo.new(calls),
          TestPlugins::TestPluginRaisesError.new(calls, false),
          TestPlugins::TestPluginThree.new(calls)
        ]
        manager = build_manager_with_plugins(plugins)

        host_info = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'localhost')
        expect { manager.connect(host_info, nil, true) }.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError)

        expect(calls).to eq([
                              'TestPluginOne:before connect',
                              'TestPluginRaisesError:before connect',
                              'TestPluginThree:before connect',
                              'TestPluginThree:after connect',
                              'TestPluginRaisesError:after connect'
                            ])
      end
    end
  end

  describe 'pipeline caching' do
    it 'builds the pipeline only once per method name' do
      calls = []
      plugins = [
        TestPlugins::TestPluginOne.new(calls),
        TestPlugins::TestPluginTwo.new(calls)
      ]
      manager = build_manager_with_plugins(plugins)

      3.times do
        manager.execute('test_call_a', nil, -> { 'result' })
      end

      cache = manager.instance_variable_get(:@pipeline_cache)
      expect(cache).to have_key('test_call_a')
      expect(cache.size).to eq(1)

      # Call a different method to verify it gets its own cache entry
      manager.execute('test_call_b', nil, -> { 'result' })
      expect(cache).to have_key('test_call_b')
      expect(cache.size).to eq(2)
    end

    it 'reuses the same pipeline object across calls' do
      calls = []
      plugins = [TestPlugins::TestPluginOne.new(calls)]
      manager = build_manager_with_plugins(plugins)

      manager.execute('test_call_a', nil, -> { 'result' })
      first_pipeline = manager.instance_variable_get(:@pipeline_cache)['test_call_a']

      manager.execute('test_call_a', nil, -> { 'result' })
      second_pipeline = manager.instance_variable_get(:@pipeline_cache)['test_call_a']

      expect(first_pipeline).to equal(second_pipeline)
    end
  end

  def service_container_with_wrapper_props(wrapper_props = {})
    container = AwsAdvancedRubyDriverWrapper::Services::ServiceContainer.new
    connection_service = double('ConnectionService', wrapper_props: wrapper_props, driver_props: Concurrent::Map.new,
                                                     current_host_info: nil)
    driver_dialect = double('DriverDialect', network_bound_methods: Set['connect'], database_property_key: :database,
                                             user_property_key: :user)
    dialect_service = double('DialectService', driver_dialect: driver_dialect)
    container.connection_service = connection_service
    container.dialect_service = dialect_service
    container
  end

  describe 'plugin loading' do
    it 'loads only the default plugin when plugins option is empty' do
      container = service_container_with_wrapper_props(wrapper_plugins: '')
      manager = described_class.new(container)

      expect(manager.num_plugins).to eq(1)
      expect(manager.plugin_in_use?(AwsAdvancedRubyDriverWrapper::Plugins::DefaultPlugin)).to be true
    end

    it 'loads default plugins (failover + initial_connection + default) when no plugins option specified' do
      container = service_container_with_wrapper_props
      manager = described_class.new(container)

      expect(manager.num_plugins).to eq(3)
      expect(manager.plugin_in_use?(AwsAdvancedRubyDriverWrapper::Plugins::FailoverPlugin)).to be true
      expect(manager.plugin_in_use?(AwsAdvancedRubyDriverWrapper::Plugins::InitialConnectionStrategyPlugin)).to be true
      expect(manager.plugin_in_use?(AwsAdvancedRubyDriverWrapper::Plugins::DefaultPlugin)).to be true
    end

    it 'raises an error when an invalid plugin code is passed' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'nonexistent_plugin')
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, 'Invalid plugin: nonexistent_plugin')
    end

    it 'raises an error when duplicate plugin codes are passed' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'failover,failover')
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, 'Duplicate plugins detected')
    end

    it 'loads the KMS kms_encryption plugin for the kms_encryption code' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'kms_encryption', encryption_kms_region: 'us-east-1',
                                                       encryption_allowed_master_key_arns: 'arn:aws:kms:us-east-1:123456789012:key/test')
      manager = described_class.new(container)

      expect(manager.plugin_in_use?(AwsAdvancedRubyDriverWrapper::Plugins::KmsEncryptionPlugin)).to be true
    end

    # The kms_encryption plugin has to see the parameters and the rows last on the way out and first on
    # the way back, so that everything before it works with plaintext.
    it 'orders the KMS kms_encryption plugin after the failover plugin' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'kms_encryption,failover', encryption_kms_region: 'us-east-1',
                                                       encryption_allowed_master_key_arns: 'arn:aws:kms:us-east-1:123456789012:key/test')
      manager = described_class.new(container)

      plugin_classes = manager.instance_variable_get(:@plugins).map(&:class)
      expect(plugin_classes.index(AwsAdvancedRubyDriverWrapper::Plugins::KmsEncryptionPlugin))
        .to be > plugin_classes.index(AwsAdvancedRubyDriverWrapper::Plugins::FailoverPlugin)
    end

    # connection_lifetime has to decide whether a call runs at all before any other plugin acts on it,
    # and its replacement connection has to pass through every other plugin's connect.
    it 'orders the connection_lifetime plugin before other plugins' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'kms_encryption,failover,initial_connection,connection_lifetime',
                                                       connection_lifetime_sec: 3600, encryption_kms_region: 'us-east-1',
                                                       encryption_allowed_master_key_arns: 'arn:aws:kms:us-east-1:123456789012:key/test')
      manager = described_class.new(container)

      expect(manager.instance_variable_get(:@plugins).first).to be_a(AwsAdvancedRubyDriverWrapper::Plugins::ConnectionLifetimePlugin)
    end

    it 'gives the connection_lifetime plugin a lower weight than every other plugin' do
      weights = described_class.plugin_weights
      lifetime_weight = weights.fetch(AwsAdvancedRubyDriverWrapper::Plugins::ConnectionLifetimePlugin)
      # A plugin registered without a weight is placed after the plugin before it, so it has no fixed
      # weight to compare.
      relative = described_class.const_get(:WEIGHT_RELATIVE_TO_PRIOR_PLUGIN)
      other_weights = weights.except(AwsAdvancedRubyDriverWrapper::Plugins::ConnectionLifetimePlugin).values - [relative]

      expect(other_weights).not_to be_empty
      expect(other_weights).to all(be > lifetime_weight)
    end

    it 'loads the connection_lifetime plugin for the connection_lifetime code' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'connection_lifetime', connection_lifetime_sec: 3600)
      manager = described_class.new(container)

      expect(manager.plugin_in_use?(AwsAdvancedRubyDriverWrapper::Plugins::ConnectionLifetimePlugin)).to be true
    end

    it 'loads the developer plugin for the dev code' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'dev')
      manager = described_class.new(container)

      expect(manager.plugin_in_use?(AwsAdvancedRubyDriverWrapper::Plugins::Dev::DeveloperPlugin)).to be true
    end

    it 'loads the connect_time plugin for the connect_time code' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'connect_time')
      manager = described_class.new(container)

      expect(manager.plugin_in_use?(AwsAdvancedRubyDriverWrapper::Plugins::ConnectTimePlugin)).to be true
    end

    # Where connect_time is listed decides which plugins' connection work its time includes.
    it 'places the connect_time plugin right after the plugin listed before it' do
      connect_time_plugin = AwsAdvancedRubyDriverWrapper::Plugins::ConnectTimePlugin
      failover_plugin = AwsAdvancedRubyDriverWrapper::Plugins::FailoverPlugin
      strategy_plugin = AwsAdvancedRubyDriverWrapper::Plugins::InitialConnectionStrategyPlugin

      plugin_classes = lambda do |codes|
        described_class.new(service_container_with_wrapper_props(wrapper_plugins: codes)).instance_variable_get(:@plugins).map(&:class)
      end

      expect(plugin_classes.call('connect_time,initial_connection,failover').first(3))
        .to eq([connect_time_plugin, strategy_plugin, failover_plugin])
      expect(plugin_classes.call('initial_connection,connect_time,failover').first(3))
        .to eq([strategy_plugin, connect_time_plugin, failover_plugin])
      expect(plugin_classes.call('initial_connection,failover,connect_time').first(3))
        .to eq([strategy_plugin, failover_plugin, connect_time_plugin])
      # A plugin with a fixed place keeps it, so one listed after connect_time can still run before it.
      expect(plugin_classes.call('failover,connect_time,initial_connection').first(3))
        .to eq([strategy_plugin, failover_plugin, connect_time_plugin])
    end

    it 'loads the execute_time plugin for the execute_time code' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'execute_time')
      manager = described_class.new(container)

      expect(manager.plugin_in_use?(AwsAdvancedRubyDriverWrapper::Plugins::ExecuteTimePlugin)).to be true
    end

    # Where execute_time is listed decides which plugins' work its time includes.
    it 'places the execute_time plugin right after the plugin listed before it' do
      execute_time_plugin = AwsAdvancedRubyDriverWrapper::Plugins::ExecuteTimePlugin
      failover_plugin = AwsAdvancedRubyDriverWrapper::Plugins::FailoverPlugin
      strategy_plugin = AwsAdvancedRubyDriverWrapper::Plugins::InitialConnectionStrategyPlugin

      plugin_classes = lambda do |codes|
        described_class.new(service_container_with_wrapper_props(wrapper_plugins: codes)).instance_variable_get(:@plugins).map(&:class)
      end

      expect(plugin_classes.call('execute_time,initial_connection,failover').first(3))
        .to eq([execute_time_plugin, strategy_plugin, failover_plugin])
      expect(plugin_classes.call('initial_connection,execute_time,failover').first(3))
        .to eq([strategy_plugin, execute_time_plugin, failover_plugin])
      expect(plugin_classes.call('initial_connection,failover,execute_time').first(3))
        .to eq([strategy_plugin, failover_plugin, execute_time_plugin])
    end

    describe 'plugins with a weight relative to the prior plugin' do
      let(:dev_plugin) { AwsAdvancedRubyDriverWrapper::Plugins::Dev::DeveloperPlugin }
      let(:failover_plugin) { AwsAdvancedRubyDriverWrapper::Plugins::FailoverPlugin }
      let(:lifetime_plugin) { AwsAdvancedRubyDriverWrapper::Plugins::ConnectionLifetimePlugin }
      let(:relative_plugin) { Class.new(AwsAdvancedRubyDriverWrapper::Plugins::Dev::DeveloperPlugin) }

      def plugin_classes_for(codes, **props)
        container = service_container_with_wrapper_props(wrapper_plugins: codes, **props)
        described_class.new(container).instance_variable_get(:@plugins).map(&:class)
      end

      after do
        described_class.plugin_classes.delete('test_relative')
        described_class.plugin_weights.delete(relative_plugin)
      end

      it 'places a plugin listed first before every plugin with a fixed weight' do
        expect(plugin_classes_for('dev,failover').first(2)).to eq([dev_plugin, failover_plugin])
      end

      it 'places the plugin right after the plugin listed before it, even when a plugin listed after both sorts first' do
        expect(plugin_classes_for('failover,dev,connection_lifetime', connection_lifetime_sec: 3600).first(3))
          .to eq([lifetime_plugin, failover_plugin, dev_plugin])
      end

      it 'keeps consecutive relative plugins in their listed order' do
        described_class.register_plugin('test_relative', relative_plugin)

        expect(plugin_classes_for('failover,dev,test_relative').first(3)).to eq([failover_plugin, dev_plugin, relative_plugin])
        expect(plugin_classes_for('failover,test_relative,dev').first(3)).to eq([failover_plugin, relative_plugin, dev_plugin])
      end

      # Checked on the weights themselves, since a sort does not have to keep plugins of equal weight in order.
      it 'gives each consecutive relative plugin one more than the plugin before it' do
        manager = described_class.new(service_container_with_wrapper_props(wrapper_plugins: 'failover'))
        failover_weight = described_class.plugin_weights.fetch(failover_plugin)

        expect(manager.send(:plugin_weights_for, [failover_plugin, dev_plugin, relative_plugin]))
          .to eq(failover_plugin => failover_weight, dev_plugin => failover_weight + 1, relative_plugin => failover_weight + 2)
      end

      it 'registers a plugin with a relative weight by default' do
        described_class.register_plugin('test_relative', relative_plugin)

        expect(described_class.plugin_weights[relative_plugin]).to eq(described_class.const_get(:WEIGHT_RELATIVE_TO_PRIOR_PLUGIN))
        expect(plugin_classes_for('failover,test_relative').first(2)).to eq([failover_plugin, relative_plugin])
      end
    end

    context 'with the fastest_response plugin code' do
      let(:fastest_response_plugin) { AwsAdvancedRubyDriverWrapper::Plugins::FastestResponse::FastestResponsePlugin }

      it 'orders the plugin after failover and before iam' do
        weights = described_class.plugin_weights
        failover_weight = weights.fetch(AwsAdvancedRubyDriverWrapper::Plugins::FailoverPlugin)
        iam_weight = weights.fetch(AwsAdvancedRubyDriverWrapper::Plugins::IamAuthPlugin)

        expect(weights.fetch(fastest_response_plugin)).to be_between(failover_weight, iam_weight).exclusive
      end
    end

    it 'does not raise an error when all plugin codes are unique' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'failover')
      expect { described_class.new(container) }.not_to raise_error
    end
  end

  describe '#ensure_single_auth_plugin' do
    it 'raises when both iam and secrets_manager are specified' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'iam,secrets_manager')
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError, /Only one authentication plugin may be used at a time/)
    end

    it 'raises when secrets_manager and iam are specified in reverse order' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'secrets_manager,iam')
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError, /Only one authentication plugin may be used at a time/)
    end

    it 'includes both conflicting plugin names in the error message' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'iam,secrets_manager')
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError, /iam.*secrets_manager|secrets_manager.*iam/)
    end

    it 'raises when iam and federated_auth are specified' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'iam,federated_auth')
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError, /iam.*federated_auth|federated_auth.*iam/)
    end

    it 'raises when secrets_manager and federated_auth are specified' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'secrets_manager,federated_auth')
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError,
                        /secrets_manager.*federated_auth|federated_auth.*secrets_manager/)
    end

    it 'does not raise when neither auth plugin is specified' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'failover')
      expect { described_class.new(container) }.not_to raise_error
    end

    it 'raises before instantiating any plugins' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'iam,secrets_manager')
      expect(AwsAdvancedRubyDriverWrapper::Plugins::IamAuthPlugin).not_to receive(:new)
      expect(AwsAdvancedRubyDriverWrapper::Plugins::SecretsManagerPlugin).not_to receive(:new)
      expect { described_class.new(container) }.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError)
    end
  end

  describe '#ensure_single_failover_plugin' do
    it 'raises when failover and gdb_failover are specified' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'failover,gdb_failover')
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError, /Only one failover plugin may be used at a time/)
    end

    it 'raises when gdb_failover and failover are specified in reverse order' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'gdb_failover,failover')
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError, /Only one failover plugin may be used at a time/)
      expect { described_class.new(container) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError, /failover.*gdb_failover|gdb_failover.*failover/)
    end

    it 'does not raise when only one failover plugin is specified' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'failover')
      expect { described_class.new(container) }.not_to raise_error
    end

    it 'does not raise when only gdb_failover is specified' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'gdb_failover')
      expect { described_class.new(container) }.not_to raise_error
    end

    it 'raises before instantiating any plugins' do
      container = service_container_with_wrapper_props(wrapper_plugins: 'failover,gdb_failover')
      expect(AwsAdvancedRubyDriverWrapper::Plugins::FailoverPlugin).not_to receive(:new)
      expect(AwsAdvancedRubyDriverWrapper::Plugins::Gdb::GdbFailoverPlugin).not_to receive(:new)
      expect { described_class.new(container) }.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::PluginConflictError)
    end
  end
end
