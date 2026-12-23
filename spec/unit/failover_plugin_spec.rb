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
require 'aws_advanced_ruby_driver_wrapper/plugins/failover_plugin'
require 'aws_advanced_ruby_driver_wrapper/plugins/failover_mode'
require 'aws_advanced_ruby_driver_wrapper/property_definition'
require 'aws_advanced_ruby_driver_wrapper/services/service_container'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/host/host_role'
require 'aws_advanced_ruby_driver_wrapper/host/host_availability'
require 'aws_advanced_ruby_driver_wrapper/ruby_method'

RSpec.describe AwsAdvancedRubyDriverWrapper::Plugins::FailoverPlugin do
  let(:host_role) { AwsAdvancedRubyDriverWrapper::Host::HostRole }
  let(:host_availability) { AwsAdvancedRubyDriverWrapper::Host::HostAvailability }
  let(:failover_mode) { AwsAdvancedRubyDriverWrapper::Plugins::FailoverMode }

  let(:writer_host) do
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
      host: 'writer-instance.xyz.us-east-1.rds.amazonaws.com',
      port: '5432',
      role: host_role::WRITER
    )
  end

  let(:reader_host) do
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
      host: 'reader-instance.xyz.us-east-1.rds.amazonaws.com',
      port: '5432',
      role: host_role::READER
    )
  end

  let(:connection) { double('connection') }
  let(:new_connection) { double('new_connection') }

  let(:driver_dialect) do
    double('driver_dialect',
           network_bound_methods: Set['connection.exec', 'connection.query'],
           closed?: false,
           close_connection: nil,
           execute: nil)
  end

  let(:db_dialect) do
    double('db_dialect', host_role: host_role::WRITER)
  end

  let(:dialect_service) do
    double('dialect_service',
           driver_dialect: driver_dialect,
           db_dialect: db_dialect,
           network_error?: false,
           read_only_error?: false)
  end

  before { allow(dialect_service).to receive(:with_query_timeout) { |_conn, **_opts, &block| block.call } }

  let(:session_state_service) do
    double('session_state_service', in_transaction?: false, 'in_transaction=': nil)
  end

  let(:host_service) do
    double('host_service',
           all_hosts: [writer_host, reader_host],
           hosts: [writer_host, reader_host],
           refresh_host_list: nil,
           force_refresh_host_list?: true,
           set_availability: nil,
           select_host: reader_host,
           host_list_provider: host_list_provider)
  end

  let(:host_list_provider) { nil }

  let(:connection_service) do
    double('connection_service',
           current_connection: connection,
           current_host_info: writer_host,
           initial_host_info: writer_host,
           'initial_host_info=': nil,
           update_current_connection: nil,
           driver_props: props)
  end

  let(:plugin_manager) do
    double('plugin_manager', connect: new_connection)
  end

  let(:retry_util) do
    double('retry_util')
  end

  let(:service_container) do
    AwsAdvancedRubyDriverWrapper::Services::ServiceContainer.new(
      connection_service,
      dialect_service,
      nil,
      host_service,
      plugin_manager,
      session_state_service,
      nil,
      nil
    )
  end

  let(:props) { Concurrent::Map.new }
  let(:plugin) { described_class.new(service_container, props) }

  before do
    allow(AwsAdvancedRubyDriverWrapper::Utils::RetryUtil).to receive(:new).and_return(retry_util)
  end

  describe 'initialization' do
    it 'raises an error when failover_reader_host_selector_strategy names an unknown strategy' do
      props[:failover_reader_host_selector_strategy] = 'randon'
      expect { plugin }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /Unsupported host selection strategy: 'randon'/)
    end

    it 'raises an error when failover_reader_host_selector_strategy is fastest_response without the fastest_response plugin' do
      props[:failover_reader_host_selector_strategy] = 'fastest_response'
      props[:wrapper_plugins] = 'failover'
      expect { plugin }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /requires the 'fastest_response' plugin/)
    end

    it 'accepts failover_reader_host_selector_strategy fastest_response with the fastest_response plugin' do
      props[:failover_reader_host_selector_strategy] = 'fastest_response'
      props[:wrapper_plugins] = 'failover,fastest_response'
      expect { plugin }.not_to raise_error
    end
  end

  describe '#subscribed_methods' do
    it 'includes connect' do
      expect(plugin.subscribed_methods).to include('connect')
    end

    it 'includes network-bound methods from the driver dialect' do
      expect(plugin.subscribed_methods).to include('connection.exec')
      expect(plugin.subscribed_methods).to include('connection.query')
    end
  end

  describe '#execute' do
    let(:pipeline_callable) { -> { :result } }

    context 'when method can be directly executed' do
      it 'passes through connection.close without failover logic' do
        result = plugin.execute(
          AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_CLOSE.name,
          pipeline_callable
        )
        expect(result).to eq(:result)
      end

      it 'sets closed_explicitly on connection.close' do
        plugin.execute(
          AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_CLOSE.name,
          pipeline_callable
        )

        # Subsequent failover should be skipped since connection was explicitly closed
        plugin.send(:failover)
      end

      it 'passes through connection.close without failover logic' do
        result = plugin.execute(
          AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_CLOSE.name,
          pipeline_callable
        )
        expect(result).to eq(:result)
      end
    end

    # ActiveRecord's liveness check (#active?) calls ping outside its error translation. A failover started
    # from there would raise out of #active? without the adapter forgetting its prepared statements, so ping
    # must stay a plain pass-through even when the connection is already closed.
    context 'when the method is connection.ping' do
      before { allow(driver_dialect).to receive(:closed?).and_return(true) }

      it 'passes through without failover logic, even on a closed connection' do
        expect(host_service).not_to receive(:force_refresh_host_list?)

        result = plugin.execute(AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_PING.name, pipeline_callable)

        expect(result).to eq(:result)
      end

      it 'is not subscribed to, so that no plugin runs for it' do
        expect(plugin.subscribed_methods).not_to include(AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_PING.name)
      end
    end

    context 'when the current connection is closed unexpectedly' do
      before do
        allow(db_dialect).to receive(:host_role).and_return(host_role::READER)
        props[:failover_mode] = 'reader_or_writer'
        plugin.connect(reader_host, props, true, -> { connection })

        allow(driver_dialect).to receive(:closed?).and_return(true)
        allow(host_service).to receive(:all_hosts).and_return([writer_host, reader_host])
        allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
        allow(db_dialect).to receive(:host_role).and_return(host_role::READER)
        allow(plugin_manager).to receive(:connect).and_return(new_connection)
        allow(connection_service).to receive(:update_current_connection)
        allow(connection_service).to receive(:current_connection).and_return(new_connection)
      end

      it 'triggers failover' do
        expect(host_service).to receive(:force_refresh_host_list?)
        expect do
          plugin.execute('connection.exec', pipeline_callable)
        end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError)
      end
    end

    context 'when a network error occurs during execution' do
      let(:network_error) { StandardError.new('connection lost') }
      let(:pipeline_callable) { -> { raise network_error } }

      before do
        # init_failover_mode must have run (normally happens during connect)
        allow(db_dialect).to receive(:host_role).and_return(host_role::WRITER)
        plugin.connect(writer_host, props, true, -> { connection })

        allow(dialect_service).to receive(:network_error?).with(network_error).and_return(true)
        allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
        allow(connection_service).to receive(:update_current_connection)
        writer_result = AwsAdvancedRubyDriverWrapper::Utils::RetryUtil::Result.new(new_connection, writer_host)
        allow(retry_util).to receive(:connect_to_writer).and_return(writer_result)
      end

      it 'invalidates current connection and triggers failover' do
        allow(driver_dialect).to receive(:close_connection)
        expect(host_service).to receive(:set_availability).with(writer_host, host_availability::UNAVAILABLE)
        expect do
          plugin.execute('connection.exec', pipeline_callable)
        end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError)
      end
    end

    context 'when a network error occurs inside a transaction' do
      let(:network_error) { StandardError.new('connection lost') }
      let(:pipeline_callable) { -> { raise network_error } }

      before do
        allow(db_dialect).to receive(:host_role).and_return(host_role::WRITER)
        plugin.connect(writer_host, props, true, -> { connection })

        allow(session_state_service).to receive(:in_transaction?).and_return(true)
        allow(dialect_service).to receive(:network_error?).with(network_error).and_return(true)
        allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
        allow(host_service).to receive(:set_availability)
        allow(connection_service).to receive(:update_current_connection)
        allow(driver_dialect).to receive(:close_connection)
        writer_result = AwsAdvancedRubyDriverWrapper::Utils::RetryUtil::Result.new(new_connection, writer_host)
        allow(retry_util).to receive(:connect_to_writer).and_return(writer_result)
      end

      it 'bounds the ROLLBACK on the application connection and leaves it open if it times out' do
        expect(dialect_service).to receive(:with_query_timeout).with(connection, close_on_timeout: false)
                                                               .and_yield
        expect(driver_dialect).to receive(:execute).with(connection, 'ROLLBACK')
        expect { plugin.execute('connection.exec', pipeline_callable) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::TransactionStateUnknownError)
      end

      it 'does not fail the failover when the ROLLBACK times out' do
        require 'aws_advanced_ruby_driver_wrapper/driver_dialects/pg_query_timeout_error'
        timeout_error = AwsAdvancedRubyDriverWrapper::DriverDialects::PgDriverDialect::QueryTimeoutError.new(5)
        allow(driver_dialect).to receive(:execute).with(connection, 'ROLLBACK').and_raise(timeout_error)
        expect(driver_dialect).not_to receive(:close_connection).with(connection)
        expect { plugin.execute('connection.exec', pipeline_callable) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::TransactionStateUnknownError)
      end
    end

    context 'when a non-network error occurs' do
      let(:app_error) { StandardError.new('syntax error') }
      let(:pipeline_callable) { -> { raise app_error } }

      before do
        allow(dialect_service).to receive(:network_error?).with(app_error).and_return(false)
      end

      it 'raises the error without triggering failover' do
        expect(driver_dialect).not_to receive(:close_connection)
        expect { plugin.execute('connection.exec', pipeline_callable) }.to raise_error(StandardError, 'syntax error')
      end
    end

    context 'when a read-only error occurs in STRICT_WRITER mode' do
      let(:read_only_error) { StandardError.new('read only') }
      let(:pipeline_callable) { -> { raise read_only_error } }

      before do
        props[:failover_mode] = 'strict_writer'
        # init_failover_mode must have run
        allow(db_dialect).to receive(:host_role).and_return(host_role::WRITER)
        plugin.connect(writer_host, props, true, -> { connection })

        allow(dialect_service).to receive(:network_error?).and_return(false)
        allow(dialect_service).to receive(:read_only_error?).with(read_only_error).and_return(true)
        allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
        allow(connection_service).to receive(:update_current_connection)
        writer_result = AwsAdvancedRubyDriverWrapper::Utils::RetryUtil::Result.new(new_connection, writer_host)
        allow(retry_util).to receive(:connect_to_writer).and_return(writer_result)
      end

      it 'triggers failover' do
        allow(driver_dialect).to receive(:close_connection)
        expect(host_service).to receive(:set_availability).with(writer_host, host_availability::UNAVAILABLE)
        expect do
          plugin.execute('connection.exec', pipeline_callable)
        end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError)
      end
    end
  end

  describe '#connect' do
    let(:pipeline_callable) { -> { connection } }

    context 'when connect failover is disabled' do
      it 'returns the connection from the pipeline' do
        allow(db_dialect).to receive(:host_role).with(connection).and_return(host_role::WRITER)
        result = plugin.connect(writer_host, props, true, pipeline_callable)
        expect(result).to eq(connection)
      end
    end

    context 'when connect failover is enabled and host is unavailable' do
      before do
        props[:enable_connect_failover] = true
        allow(reader_host).to receive(:availability).and_return(host_availability::UNAVAILABLE)
        allow(host_service).to receive(:hosts).and_return([reader_host])
        allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
        allow(connection_service).to receive(:current_connection).and_return(new_connection)
        allow(connection_service).to receive(:update_current_connection)
        writer_result = AwsAdvancedRubyDriverWrapper::Utils::RetryUtil::Result.new(new_connection, writer_host)
        allow(retry_util).to receive(:connect_to_writer).and_return(writer_result)
      end

      it 'refreshes host list, performs failover, and returns the new connection' do
        expect(host_service).to receive(:refresh_host_list).at_least(:once)
        result = plugin.connect(reader_host, props, true, pipeline_callable)
        expect(result).to eq(new_connection)
      end
    end

    context 'when connect failover is enabled and connection raises a network error' do
      let(:network_error) { StandardError.new('connection refused') }
      let(:failing_callable) { -> { raise network_error } }

      let(:non_cluster_host) do
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: 'my-instance.xyz.us-east-1.rds.amazonaws.com',
          port: '5432',
          role: host_role::WRITER
        )
      end

      before do
        props[:enable_connect_failover] = true
        allow(connection_service).to receive(:initial_host_info).and_return(non_cluster_host)
        allow(dialect_service).to receive(:network_error?).with(network_error).and_return(true)
        allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
        allow(connection_service).to receive(:current_connection).and_return(new_connection)
        allow(connection_service).to receive(:update_current_connection)
        writer_result = AwsAdvancedRubyDriverWrapper::Utils::RetryUtil::Result.new(new_connection, writer_host)
        allow(retry_util).to receive(:connect_to_writer).and_return(writer_result)
      end

      it 'marks host unavailable, performs failover, and returns the new connection' do
        expect(host_service).to receive(:set_availability).with(non_cluster_host, host_availability::UNAVAILABLE)
        result = plugin.connect(non_cluster_host, props, false, failing_callable)
        expect(result).to eq(new_connection)
      end
    end
  end

  describe 'missing cluster_instance_host_pattern' do
    let(:non_rds_host) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: '10.0.0.12', port: '5432') }
    let(:pipeline_callable) { -> { connection } }
    let(:pattern_missing) { true }
    let(:host_list_provider) { double('rds_host_list_provider', instance_host_pattern_missing?: pattern_missing) }
    let(:log_output) { StringIO.new }
    let(:original_logger) { AwsAdvancedRubyDriverWrapper.logger }

    before do
      allow(connection_service).to receive(:initial_host_info).and_return(non_rds_host)
      described_class::MISSING_PATTERN_WARNED_HOSTS.clear
      original_logger
      # A logger at the default level, so the test also shows the warning is visible without debug logging.
      AwsAdvancedRubyDriverWrapper.logger = Logger.new(log_output, level: Logger::INFO)
    end

    after do
      AwsAdvancedRubyDriverWrapper.logger = original_logger
      described_class::MISSING_PATTERN_WARNED_HOSTS.clear
    end

    context 'when failover is listed explicitly in wrapper_plugins' do
      before { props[:wrapper_plugins] = 'failover,initial_connection' }

      it 'returns the connection and logs a warning naming the host and both fixes' do
        expect(plugin.connect(non_rds_host, props, true, pipeline_callable)).to eq(connection)
        expect(log_output.string).to include('WARN')
        expect(log_output.string).to include("'10.0.0.12' is not a recognized RDS endpoint")
        expect(log_output.string).to include('Failover will fail with FailoverFailedError')
        expect(log_output.string).to include('Set cluster_instance_host_pattern')
        expect(log_output.string).to include('?.XXX.us-east-1.rds.amazonaws.com')
        expect(log_output.string).to include('remove failover from wrapper_plugins')
      end

      it 'keeps the initial connection open' do
        expect(driver_dialect).not_to receive(:close_connection)
        plugin.connect(non_rds_host, props, true, pipeline_callable)
      end

      it 'does not check connections other than the initial one' do
        expect(plugin.connect(non_rds_host, props, false, pipeline_callable)).to eq(connection)
        expect(log_output.string).to be_empty
      end

      context 'when the dialect is not a cluster dialect' do
        # Single RDS instances and community databases use a host list provider without instance templates.
        let(:host_list_provider) { double('connection_string_host_list_provider') }

        it 'returns the connection without logging a warning' do
          expect(plugin.connect(non_rds_host, props, true, pipeline_callable)).to eq(connection)
          expect(log_output.string).to be_empty
        end
      end

      context 'when the host is a recognized RDS endpoint or cluster_instance_host_pattern is set' do
        let(:pattern_missing) { false }

        it 'returns the connection without logging a warning' do
          expect(plugin.connect(non_rds_host, props, true, pipeline_callable)).to eq(connection)
          expect(log_output.string).to be_empty
        end
      end
    end

    context 'when failover comes from the default plugin list' do
      it 'returns the connection and logs a warning naming the host and both fixes' do
        expect(plugin.connect(non_rds_host, props, true, pipeline_callable)).to eq(connection)
        expect(log_output.string).to include('WARN')
        expect(log_output.string).to include("'10.0.0.12' is not a recognized RDS endpoint")
        expect(log_output.string).to include('Set cluster_instance_host_pattern')
        expect(log_output.string).to include('set wrapper_plugins to a list without failover')
      end

      it 'logs the warning again after the caches are cleared' do
        plugin.connect(non_rds_host, props, true, pipeline_callable)
        AwsAdvancedRubyDriverWrapper.clear_caches
        described_class.new(service_container, props).connect(non_rds_host, props, true, pipeline_callable)

        expect(log_output.string.scan('is not a recognized RDS endpoint').size).to eq(2)
      end

      it 'logs the warning once per host' do
        plugin.connect(non_rds_host, props, true, pipeline_callable)
        described_class.new(service_container, props).connect(non_rds_host, props, true, pipeline_callable)

        expect(log_output.string.scan('is not a recognized RDS endpoint').size).to eq(1)
      end

      context 'when the host is a recognized RDS endpoint or cluster_instance_host_pattern is set' do
        let(:pattern_missing) { false }

        it 'does not log a warning' do
          plugin.connect(non_rds_host, props, true, pipeline_callable)
          expect(log_output.string).to be_empty
        end
      end
    end

    describe 'during failover' do
      before do
        plugin.connect(non_rds_host, props, true, pipeline_callable)
        allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
      end

      it 'fails writer failover immediately, without discovering the topology or connecting' do
        expect(host_service).not_to receive(:force_refresh_host_list?)
        expect(retry_util).not_to receive(:connect_to_writer)

        expect { plugin.send(:failover) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError) { |error|
            expect(error.message).to start_with('Failover is not possible. ')
            expect(error.message).to include("'10.0.0.12' is not a recognized RDS endpoint and cluster_instance_host_pattern is not set")
            expect(error.message).to include('Set cluster_instance_host_pattern')
            expect(error.message).to include('set wrapper_plugins to a list without failover')
          }
      end

      it 'fails reader failover immediately' do
        plugin.instance_variable_set(:@failover_mode, failover_mode::READER_OR_WRITER)
        expect(host_service).not_to receive(:force_refresh_host_list?)
        expect(plugin_manager).not_to receive(:connect)

        expect { plugin.send(:failover) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError, /cluster_instance_host_pattern is not set/)
      end

      it 'counts the attempt as a failed failover' do
        counters = described_class::FailoverCounters.new(
          triggered: double('triggered', inc: nil), succeeded: double('succeeded', inc: nil), failed: double('failed', inc: nil)
        )
        plugin.instance_variable_set(:@writer_failover_counters, counters)
        expect(counters.failed).to receive(:inc)

        expect { plugin.send(:failover) }.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError)
      end

      context 'when a network error interrupts a call' do
        let(:network_error) { StandardError.new('connection reset') }

        before do
          allow(dialect_service).to receive(:network_error?).with(network_error).and_return(true)
          allow(session_state_service).to receive(:in_transaction?).and_return(true)
        end

        it 'rolls back the open transaction and raises FailoverFailedError caused by the original error' do
          expect(driver_dialect).to receive(:execute).with(connection, 'ROLLBACK')
          expect(host_service).not_to receive(:force_refresh_host_list?)

          expect { plugin.execute('connection.exec', -> { raise network_error }) }
            .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError) { |error|
              expect(error.message).to include('cluster_instance_host_pattern is not set')
              expect(error.cause).to eq(network_error)
            }
        end

        it 're-raises the original error when the connection was closed explicitly' do
          plugin.execute(AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_CLOSE.name, -> {})

          expect { plugin.execute('connection.exec', -> { raise network_error }) }.to raise_error(network_error)
        end
      end

      it 'raises FailoverFailedError when a call finds the connection closed' do
        allow(driver_dialect).to receive(:closed?).and_return(true)

        expect { plugin.execute('connection.exec', -> { :result }) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError, /cluster_instance_host_pattern is not set/)
      end

      it 'raises FailoverFailedError when a connect is failed over with enable_connect_failover' do
        props[:enable_connect_failover] = true
        network_error = StandardError.new('connection refused')
        allow(dialect_service).to receive(:network_error?).with(network_error).and_return(true)

        expect { plugin.connect(non_rds_host, props, false, -> { raise network_error }) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError, /cluster_instance_host_pattern is not set/)
      end

      context 'when the instance host pattern is not missing' do
        let(:pattern_missing) { false }

        it 'fails over as usual' do
          writer_result = AwsAdvancedRubyDriverWrapper::Utils::RetryUtil::Result.new(new_connection, writer_host)
          allow(retry_util).to receive(:connect_to_writer).and_return(writer_result)

          expect { plugin.send(:failover) }.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError)
        end
      end
    end
  end

  describe 'verified_connection (stale DNS)' do
    let(:pipeline_callable) { -> { connection } }

    context 'when host is not a writer cluster endpoint' do
      it 'returns the connection without verification' do
        result = plugin.connect(writer_host, props, true, pipeline_callable)
        expect(result).to eq(connection)
      end
    end

    context 'when writer cluster resolves to the writer' do
      let(:writer_cluster_host) do
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: 'my-cluster.cluster-xyz.us-east-1.rds.amazonaws.com',
          port: '5432',
          role: host_role::WRITER
        )
      end

      before do
        allow(connection_service).to receive(:initial_host_info).and_return(writer_cluster_host)
        allow(db_dialect).to receive(:host_role).with(connection).and_return(host_role::WRITER)
      end

      it 'returns the connection and refreshes host list' do
        expect(host_service).to receive(:refresh_host_list)
        result = plugin.connect(writer_cluster_host, props, true, pipeline_callable)
        expect(result).to eq(connection)
      end

      it 'bounds the role check on a connection the wrapper has not handed out, closing it on timeout' do
        allow(host_service).to receive(:refresh_host_list)
        expect(dialect_service).to receive(:with_query_timeout).with(connection, close_on_timeout: true)
                                                               .and_yield
        plugin.connect(writer_cluster_host, props, true, pipeline_callable)
      end
    end

    context 'when writer cluster resolves to a reader (stale DNS)' do
      let(:writer_cluster_host) do
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: 'my-cluster.cluster-xyz.us-east-1.rds.amazonaws.com',
          port: '5432',
          role: host_role::WRITER
        )
      end

      before do
        allow(connection_service).to receive(:initial_host_info).and_return(writer_cluster_host)
        allow(db_dialect).to receive(:host_role).with(connection).and_return(host_role::READER)
        allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
        allow(host_service).to receive(:all_hosts).and_return([writer_host, reader_host])
        allow(plugin_manager).to receive(:connect).and_return(new_connection)
      end

      it 'redirects to the writer instance' do
        expect(plugin_manager).to receive(:connect).with(writer_host, props, false, plugin_to_skip: plugin)
        expect(driver_dialect).to receive(:close_connection).with(connection)
        result = plugin.connect(writer_cluster_host, props, true, pipeline_callable)
        expect(result).to eq(new_connection)
      end

      it 'closes the reader connection when the writer is not in the allowed hosts' do
        allow(host_service).to receive(:hosts).and_return([reader_host])
        expect(driver_dialect).to receive(:close_connection).with(connection)
        expect { plugin.connect(writer_cluster_host, props, true, pipeline_callable) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /not in allowed hosts/)
      end

      it 'raises WriterRedirectFailedError and closes the reader connection when the topology has no writer instance' do
        allow(host_service).to receive(:all_hosts).and_return([])
        expect(plugin_manager).not_to receive(:connect)
        expect(driver_dialect).to receive(:close_connection).with(connection)
        expect { plugin.connect(writer_cluster_host, props, true, pipeline_callable) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::WriterRedirectFailedError,
                          /my-cluster\.cluster-xyz.*reached a reader.*no writer instance is known from the topology\.$/)
      end

      it 'raises WriterRedirectFailedError when the topology only lists the writer cluster endpoint' do
        allow(host_service).to receive(:all_hosts).and_return([writer_cluster_host])
        expect(plugin_manager).not_to receive(:connect)
        expect(driver_dialect).to receive(:close_connection).with(connection)
        expect { plugin.connect(writer_cluster_host, props, true, pipeline_callable) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::WriterRedirectFailedError,
                          /no writer instance is known from the topology/)
      end
    end

    context 'when the host is a Global Database writer endpoint' do
      let(:global_writer_host) do
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: 'my-gdb.global-xyz.global.rds.amazonaws.com',
          port: '5432',
          role: host_role::WRITER
        )
      end

      before do
        allow(connection_service).to receive(:initial_host_info).and_return(global_writer_host)
        allow(host_service).to receive(:all_hosts).and_return([writer_host, reader_host])
      end

      it 'returns the connection when it is to the writer' do
        allow(db_dialect).to receive(:host_role).with(connection).and_return(host_role::WRITER)
        expect(host_service).to receive(:refresh_host_list)
        expect(plugin.connect(global_writer_host, props, true, pipeline_callable)).to eq(connection)
        expect(db_dialect).to have_received(:host_role).with(connection)
      end

      it 'redirects to the writer instance when the endpoint reaches a reader' do
        allow(db_dialect).to receive(:host_role).with(connection).and_return(host_role::READER)
        expect(plugin_manager).to receive(:connect).with(writer_host, props, false, plugin_to_skip: plugin)
        expect(driver_dialect).to receive(:close_connection).with(connection)
        expect(connection_service).to receive(:initial_host_info=).with(writer_host)
        expect(plugin.connect(global_writer_host, props, true, pipeline_callable)).to eq(new_connection)
      end

      it 'raises WriterRedirectFailedError when the topology only lists the endpoint itself' do
        allow(db_dialect).to receive(:host_role).with(connection).and_return(host_role::READER)
        allow(host_service).to receive(:all_hosts).and_return([global_writer_host])
        expect(plugin_manager).not_to receive(:connect)
        expect(driver_dialect).to receive(:close_connection).with(connection)
        expect { plugin.connect(global_writer_host, props, true, pipeline_callable) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::WriterRedirectFailedError, /my-gdb\.global-xyz/)
      end
    end

    {
      'reader cluster' => 'my-cluster.cluster-ro-xyz.us-east-1.rds.amazonaws.com',
      'DB cluster group writer' => 'group-test-name.rw-XYZ.db-cluster-group.us-east-2.rds.amazonaws.com'
    }.each do |endpoint, host|
      context "when the host is a #{endpoint} endpoint" do
        let(:endpoint_host) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: host, port: '5432') }

        before do
          props[:failover_mode] = 'strict_writer'
          allow(connection_service).to receive(:initial_host_info).and_return(endpoint_host)
        end

        it 'returns the connection without verification, even with an explicit strict_writer' do
          expect(plugin.connect(endpoint_host, props, true, pipeline_callable)).to eq(connection)
          expect(db_dialect).not_to have_received(:host_role)
        end
      end
    end

    context 'when the host is a custom domain or an IP address' do
      let(:custom_domain_host) do
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'db.example.internal', port: '5432', role: host_role::WRITER)
      end

      before do
        allow(connection_service).to receive(:initial_host_info).and_return(custom_domain_host)
        allow(db_dialect).to receive(:host_role).with(connection).and_return(host_role::READER)
        allow(host_service).to receive(:all_hosts).and_return([writer_host, reader_host])
      end

      context 'with failover_mode explicitly set to strict_writer' do
        before { props[:failover_mode] = 'strict_writer' }

        it 'returns the connection when it is to the writer' do
          allow(db_dialect).to receive(:host_role).with(connection).and_return(host_role::WRITER)
          expect(host_service).to receive(:refresh_host_list)
          expect(plugin.connect(custom_domain_host, props, true, pipeline_callable)).to eq(connection)
          expect(db_dialect).to have_received(:host_role).with(connection)
        end

        it 'redirects to the writer instance when the host resolves to a reader' do
          expect(plugin_manager).to receive(:connect).with(writer_host, props, false, plugin_to_skip: plugin)
          expect(driver_dialect).to receive(:close_connection).with(connection)
          expect(connection_service).to receive(:initial_host_info=).with(writer_host)
          expect(plugin.connect(custom_domain_host, props, true, pipeline_callable)).to eq(new_connection)
        end

        it 'verifies an IP address host' do
          ip_host = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: '10.0.0.12', port: '5432')
          allow(connection_service).to receive(:initial_host_info).and_return(ip_host)
          expect(plugin_manager).to receive(:connect).with(writer_host, props, false, plugin_to_skip: plugin)
          expect(driver_dialect).to receive(:close_connection).with(connection)
          expect(plugin.connect(ip_host, props, true, pipeline_callable)).to eq(new_connection)
          expect(db_dialect).to have_received(:host_role).with(connection)
        end

        it 'raises and closes the connection when the topology only knows the host itself as the writer' do
          other_case = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'DB.Example.Internal', port: '5432',
                                                                        role: host_role::WRITER)
          allow(host_service).to receive(:all_hosts).and_return([other_case])
          expect(plugin_manager).not_to receive(:connect)
          expect(driver_dialect).to receive(:close_connection).with(connection)
          expect { plugin.connect(custom_domain_host, props, true, pipeline_callable) }
            .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::WriterRedirectFailedError,
                            /db\.example\.internal reached a reader.*no writer instance is known from the topology/)
        end

        context 'when cluster_instance_host_pattern is missing' do
          let(:host_list_provider) { double('host_list_provider', instance_host_pattern_missing?: true) }

          it 'raises without redirecting to the bare instance identifier, naming the missing setting' do
            expect(plugin_manager).not_to receive(:connect)
            expect(driver_dialect).to receive(:close_connection).with(connection)
            expect { plugin.connect(custom_domain_host, props, true, pipeline_callable) }
              .to raise_error(
                AwsAdvancedRubyDriverWrapper::Errors::WriterRedirectFailedError,
                /redirected to the writer instance\. The connection host 'db\.example\.internal'.*cluster_instance_host_pattern/
              )
          end
        end

        it 'closes the reader connection when connecting to the writer instance fails' do
          allow(plugin_manager).to receive(:connect).and_raise(StandardError, 'connect failed')
          expect(driver_dialect).to receive(:close_connection).with(connection)
          expect { plugin.connect(custom_domain_host, props, true, pipeline_callable) }
            .to raise_error(StandardError, 'connect failed')
        end

        context 'with enable_connect_failover' do
          before { props[:enable_connect_failover] = true }

          it 'redirects to the writer instance when the host resolves to a reader' do
            expect(plugin_manager).to receive(:connect).with(writer_host, props, false, plugin_to_skip: plugin)
            expect(plugin.connect(custom_domain_host, props, true, pipeline_callable)).to eq(new_connection)
          end
        end

        it 'does not verify an RDS instance endpoint' do
          allow(connection_service).to receive(:initial_host_info).and_return(writer_host)
          expect(plugin.connect(writer_host, props, true, pipeline_callable)).to eq(connection)
          expect(db_dialect).not_to have_received(:host_role)
        end
      end

      context 'without an explicit failover_mode' do
        it 'returns the connection without verification, even though the inferred mode is strict_writer' do
          expect(plugin.connect(custom_domain_host, props, true, pipeline_callable)).to eq(connection)
          expect(plugin.send(:instance_variable_get, :@failover_mode)).to eq(failover_mode::STRICT_WRITER)
          expect(db_dialect).not_to have_received(:host_role)
        end
      end

      %w[strict_reader reader_or_writer].each do |mode|
        context "with failover_mode explicitly set to #{mode}" do
          before { props[:failover_mode] = mode }

          it 'returns the connection without verification' do
            expect(plugin.connect(custom_domain_host, props, true, pipeline_callable)).to eq(connection)
            expect(db_dialect).not_to have_received(:host_role)
          end
        end
      end
    end
  end

  describe 'failover_reader' do
    before do
      props[:failover_timeout_sec] = 5
      props[:failover_mode] = 'reader_or_writer'
      allow(db_dialect).to receive(:host_role).and_return(host_role::READER)
      plugin.connect(writer_host, props, true, -> { connection })

      allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
      allow(plugin_manager).to receive(:connect).and_return(new_connection)
      allow(db_dialect).to receive(:host_role).and_return(host_role::READER)
      allow(connection_service).to receive(:update_current_connection)
      allow(connection_service).to receive(:current_connection).and_return(new_connection)
    end

    it 'connects to a reader and raises FailoverSuccessError' do
      expect(connection_service).to receive(:update_current_connection).with(new_connection, anything)
      expect do
        plugin.send(:failover)
      end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError)
    end
  end

  describe 'failover_writer' do
    before do
      props[:failover_timeout_sec] = 5
      props[:failover_mode] = 'strict_writer'
      allow(db_dialect).to receive(:host_role).and_return(host_role::WRITER)
      plugin.connect(writer_host, props, true, -> { connection })

      allow(host_service).to receive(:force_refresh_host_list?).and_return(true)
      writer_result = AwsAdvancedRubyDriverWrapper::Utils::RetryUtil::Result.new(new_connection, writer_host)
      allow(retry_util).to receive(:connect_to_writer).and_return(writer_result)
      allow(connection_service).to receive(:update_current_connection)
      allow(connection_service).to receive(:current_connection).and_return(new_connection)
    end

    it 'connects to a writer and raises FailoverSuccessError' do
      expect(connection_service).to receive(:update_current_connection).with(new_connection, anything)
      expect do
        plugin.send(:failover)
      end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError)
    end

    it 'propagates the topology-discovery failure when the refresh is unsuccessful' do
      allow(host_service).to receive(:force_refresh_host_list?).and_return(false)

      expect do
        plugin.send(:failover)
      end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError, /discover the new topology/)
    end

    it 'propagates the writer-connect timeout rather than masking it' do
      allow(retry_util).to receive(:connect_to_writer).and_raise(Timeout::Error)

      expect do
        plugin.send(:failover)
      end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError, /Writer failover timed out/)
    end

    it 'raises the generic writer-connect failure when no writer connection is returned' do
      allow(retry_util).to receive(:connect_to_writer).and_return(nil)

      expect do
        plugin.send(:failover)
      end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError, /Unable to connect to a writer instance/)
    end

    context 'when in a transaction' do
      before do
        allow(session_state_service).to receive(:in_transaction?).and_return(true)
        allow(session_state_service).to receive(:in_transaction=)
      end

      it 'raises TransactionStateUnknownError' do
        expect do
          plugin.send(:failover)
        end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::TransactionStateUnknownError)
      end

      it 'resets the transaction state' do
        expect(session_state_service).to receive(:in_transaction=).with(false)
        begin
          plugin.send(:failover)
        rescue AwsAdvancedRubyDriverWrapper::Errors::TransactionStateUnknownError
          nil
        end
      end
    end
  end

  describe 'failover mode initialization' do
    context 'when failover_mode is set explicitly' do
      before { props[:failover_mode] = 'strict_reader' }

      it 'uses the explicit mode' do
        allow(db_dialect).to receive(:host_role).and_return(host_role::WRITER)
        plugin.connect(writer_host, props, true, -> { connection })
        expect(plugin.send(:instance_variable_get, :@failover_mode)).to eq(failover_mode::STRICT_READER)
      end
    end

    context 'when failover_mode is not set and connecting to a reader cluster' do
      let(:reader_cluster_host) do
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: 'my-cluster.cluster-ro-xyz.us-east-1.rds.amazonaws.com',
          port: '5432',
          role: host_role::READER
        )
      end

      before do
        allow(connection_service).to receive(:initial_host_info).and_return(reader_cluster_host)
        allow(db_dialect).to receive(:host_role).and_return(host_role::READER)
      end

      it 'defaults to READER_OR_WRITER' do
        plugin.connect(reader_cluster_host, props, true, -> { connection })
        expect(plugin.send(:instance_variable_get, :@failover_mode)).to eq(failover_mode::READER_OR_WRITER)
      end
    end

    context 'when failover_mode is not set and connecting to a writer cluster' do
      before do
        allow(db_dialect).to receive(:host_role).and_return(host_role::WRITER)
      end

      it 'defaults to STRICT_WRITER' do
        plugin.connect(writer_host, props, true, -> { connection })
        expect(plugin.send(:instance_variable_get, :@failover_mode)).to eq(failover_mode::STRICT_WRITER)
      end
    end
  end

  describe 'telemetry' do
    include TelemetryHelper

    let(:telemetry_factory) { AwsAdvancedRubyDriverWrapper::Utils::Telemetry::TelemetryFactory.new(telemetry_props) }
    let(:service_container) do
      AwsAdvancedRubyDriverWrapper::Services::ServiceContainer.new(
        connection_service, dialect_service, nil, host_service, plugin_manager, session_state_service, nil, nil,
        telemetry_factory
      )
    end

    def fail_over
      in_application_span do
        expect { plugin.send(:failover) }.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError)
      end
    end

    context 'with a writer failover' do
      before do
        props[:failover_timeout_sec] = 5
        props[:failover_mode] = 'strict_writer'
        plugin.connect(writer_host, props, true, -> { connection })
        writer_result = AwsAdvancedRubyDriverWrapper::Utils::RetryUtil::Result.new(new_connection, writer_host)
        allow(retry_util).to receive(:connect_to_writer).and_return(writer_result)
      end

      it 'records a successful failover as a succeeded span and counts it' do
        triggered = counter_value('writer_failover.triggered.count')
        succeeded = counter_value('writer_failover.completed.success.count')

        fail_over

        span = span_named('failover to writer host')
        expect(span.parent_span_id).to eq(span_named('application').span_id)
        expect(span.status.code).to eq(OpenTelemetry::Trace::Status::OK)
        expect(span.attributes).to include('exception_type' => 'AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError')
        expect(counter_value('writer_failover.triggered.count')).to eq(triggered + 1)
        expect(counter_value('writer_failover.completed.success.count')).to eq(succeeded + 1)
      end

      it 'counts a failover that reconnected inside a transaction as succeeded' do
        allow(session_state_service).to receive(:in_transaction?).and_return(true)
        succeeded = counter_value('writer_failover.completed.success.count')
        failed = counter_value('writer_failover.completed.failed.count')

        fail_over

        expect(span_named('failover to writer host').status.code).to eq(OpenTelemetry::Trace::Status::OK)
        expect(counter_value('writer_failover.completed.success.count')).to eq(succeeded + 1)
        expect(counter_value('writer_failover.completed.failed.count')).to eq(failed)
      end

      it 'records a failed failover as a failed span and counts it' do
        allow(host_service).to receive(:force_refresh_host_list?).and_return(false)
        failed = counter_value('writer_failover.completed.failed.count')

        fail_over

        span = span_named('failover to writer host')
        expect(span.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
        expect(span.attributes).to include('exception_type' => 'AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError')
        expect(counter_value('writer_failover.completed.failed.count')).to eq(failed + 1)
      end

      it 'keeps the failover outcome when submitting its trace copy fails' do
        props[:telemetry_failover_additional_top_trace] = true
        failing_plugin = described_class.new(service_container, props)
        failing_plugin.connect(writer_host, props, true, -> { connection })
        allow(telemetry_factory).to receive(:post_copy).and_raise(StandardError, 'exporter failure')

        expect { failing_plugin.send(:failover) }.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError)
      end

      it 'records a failover that a failed connect triggered' do
        props[:enable_connect_failover] = true
        allow(dialect_service).to receive(:network_error?).and_return(true)
        succeeded = counter_value('writer_failover.completed.success.count')

        in_application_span { plugin.connect(writer_host, props, false, -> { raise IOError, 'connection refused' }) }

        expect(connection_service).to have_received(:update_current_connection).with(new_connection, anything)
        span = span_named('failover to writer host')
        expect(span.parent_span_id).to eq(span_named('application').span_id)
        expect(span.status.code).to eq(OpenTelemetry::Trace::Status::OK)
        expect(counter_value('writer_failover.completed.success.count')).to eq(succeeded + 1)
      end

      it 'does not submit the failover as a trace of its own unless asked to' do
        fail_over

        expect(span_named('copy: failover to writer host')).to be_nil
      end

      context 'with telemetry_failover_additional_top_trace enabled' do
        let(:props) { Concurrent::Map.new.tap { |map| map[:telemetry_failover_additional_top_trace] = true } }

        it 'also submits the failover as a trace of its own' do
          fail_over

          copy = span_named('copy: failover to writer host')
          expect(copy.parent_span_id).to eq(OpenTelemetry::Trace::INVALID_SPAN_ID)
          expect(copy.attributes).to include('source_trace_id' => span_named('application').hex_trace_id)
        end
      end
    end

    context 'with a reader failover' do
      before do
        props[:failover_timeout_sec] = 5
        props[:failover_mode] = 'reader_or_writer'
        allow(db_dialect).to receive(:host_role).and_return(host_role::READER)
        plugin.connect(writer_host, props, true, -> { connection })
      end

      it 'records the failover as a reader failover' do
        triggered = counter_value('reader_failover.triggered.count')
        succeeded = counter_value('reader_failover.completed.success.count')

        fail_over

        expect(span_named('failover to replica').status.code).to eq(OpenTelemetry::Trace::Status::OK)
        expect(counter_value('reader_failover.triggered.count')).to eq(triggered + 1)
        expect(counter_value('reader_failover.completed.success.count')).to eq(succeeded + 1)
      end

      it 'records a failed reader failover as a failed span and counts it' do
        allow(host_service).to receive(:force_refresh_host_list?).and_return(false)
        failed = counter_value('reader_failover.completed.failed.count')

        fail_over

        expect(span_named('failover to replica').status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
        expect(counter_value('reader_failover.completed.failed.count')).to eq(failed + 1)
      end
    end
  end
end
