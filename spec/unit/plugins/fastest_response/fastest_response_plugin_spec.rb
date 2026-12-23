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

require_relative '../../../spec_helper'
require 'concurrent/map'
require 'aws_advanced_ruby_driver_wrapper/plugins/fastest_response/fastest_response_plugin'
require 'aws_advanced_ruby_driver_wrapper/plugins/fastest_response/response_time_monitor'
require 'aws_advanced_ruby_driver_wrapper/host/fastest_response_selector'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/property_definition'

RSpec.describe AwsAdvancedRubyDriverWrapper::Plugins::FastestResponse::FastestResponsePlugin do
  let(:monitor_class) { AwsAdvancedRubyDriverWrapper::Plugins::FastestResponse::ResponseTimeMonitor }
  let(:selector) { AwsAdvancedRubyDriverWrapper::Host::FastestResponseSelector }
  let(:property_definition) { AwsAdvancedRubyDriverWrapper::PropertyDefinition }
  let(:host_info) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'reader-1', port: 5432, role: :reader) }
  let(:other_host) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'reader-2', port: 5432, role: :reader) }
  let(:wrapper_props) { Concurrent::Map.new.tap { |m| m[:cluster_id] = 'cluster-1' } }
  let(:driver_props) { Concurrent::Map.new }
  let(:prefixed_wrapper_config) { Concurrent::Map.new }
  let(:prefixed_driver_config) { Concurrent::Map.new }
  let(:connection_service) do
    double('ConnectionService', wrapper_props:, driver_props:, prefixed_wrapper_config:, prefixed_driver_config:)
  end
  let(:driver_dialect) { double('DriverDialect', query_timeout_property: %i[driver_props read_timeout], apply_monitoring_defaults: nil) }
  let(:dialect_service) { double('DialectService', driver_dialect:) }
  let(:host_service) { double('HostService', all_hosts: [host_info, other_host]) }
  let(:monitor_service) { double('MonitorService', register_type: nil) }
  let(:service_container) do
    double('ServiceContainer', connection_service:, dialect_service:, host_service:, monitor_service:)
  end
  let(:props) { Concurrent::Map.new }
  let(:plugin) { described_class.new(service_container, props) }
  let(:settings) { plugin.instance_variable_get(:@settings) }
  let(:connection) { double('Connection') }
  let(:pipeline_callable) { -> { connection } }

  before do
    selector.clear_cache
    allow(monitor_class).to receive(:ensure_monitor)
  end

  after { selector.clear_cache }

  describe '#subscribed_methods' do
    context 'when the plugin is created' do
      it 'subscribes to connect and close only' do
        expect(plugin.subscribed_methods).to eq(Set['connect', 'connection.close'])
      end
    end
  end

  describe '#initialize' do
    context 'when the plugin is created' do
      it 'registers the response time monitor type with a ten minute expiry' do
        plugin

        expect(monitor_service).to have_received(:register_type).with(monitor_class::MONITOR_TYPE, expiration_timeout_sec: 600)
      end
    end

    context 'with a measurement interval longer than five minutes' do
      before { props[:fastest_response_measurement_interval_sec] = 900.0 }

      it 'keeps the monitor registered for twice the interval' do
        plugin

        expect(monitor_service).to have_received(:register_type).with(monitor_class::MONITOR_TYPE, expiration_timeout_sec: 1800.0)
      end
    end

    context 'with a driver dialect that has no query timeout property' do
      before { allow(driver_dialect).to receive(:query_timeout_property).and_return(nil) }

      it 'applies no measurement timeout' do
        expect([settings.driver_props.key?(:read_timeout), settings.wrapper_props.key?(:pg_query_timeout_sec)]).to eq([false, false])
      end
    end

    context 'with a measurement timeout' do
      it 'passes it to the monitors' do
        props[:fastest_response_measurement_timeout_sec] = 4

        expect(settings.timeout_sec).to eq(4.0)
      end
    end

    context 'with frt_monitoring_ overrides' do
      before do
        prefixed_driver_config[property_definition::FRT_MONITORING_PREFIX] = Concurrent::Map.new.tap { |m| m[:read_timeout] = 2 }
        prefixed_wrapper_config[property_definition::FRT_MONITORING_PREFIX] = Concurrent::Map.new.tap { |m| m[:monitor_marker] = 'frt' }
      end

      it "merges the driver overrides onto the monitor's driver props" do
        expect(settings.driver_props[:read_timeout]).to eq(2)
      end

      it "merges the wrapper overrides onto the monitor's wrapper props" do
        expect(settings.wrapper_props[:monitor_marker]).to eq('frt')
      end

      it "does not change the connection's own props" do
        plugin

        expect(driver_props.key?(:read_timeout)).to be(false)
        expect(wrapper_props.key?(:monitor_marker)).to be(false)
      end
    end

    context 'with the default measurement timeout on a non-PostgreSQL driver' do
      it "applies the timeout as the monitor's read timeout" do
        expect(settings.driver_props[:read_timeout]).to eq(10.0)
      end
    end

    context 'with a fractional measurement timeout on a non-PostgreSQL driver' do
      before { props[:fastest_response_measurement_timeout_sec] = 0.5 }

      it 'rounds the read timeout up to a whole second, since the driver would truncate it to none' do
        expect(settings.driver_props[:read_timeout]).to eq(1)
      end

      it 'sizes the measurement deadline on the rounded timeout' do
        expect(settings.timeout_sec).to eq(1)
      end
    end

    context 'with a fractional read_timeout inherited from the connection on a non-PostgreSQL driver' do
      before { driver_props[:read_timeout] = 0.5 }

      it 'rounds it up too, since the driver would truncate it to none' do
        expect(settings.driver_props[:read_timeout]).to eq(1)
      end
    end

    context 'with a fractional measurement timeout on a PostgreSQL driver' do
      before do
        allow(driver_dialect).to receive(:query_timeout_property).and_return(%i[wrapper_props pg_query_timeout_sec])
        props[:fastest_response_measurement_timeout_sec] = 0.5
      end

      it 'keeps the fraction' do
        expect(settings.wrapper_props[:pg_query_timeout_sec]).to eq(0.5)
      end
    end

    context 'with a measurement timeout of zero on a non-PostgreSQL driver' do
      before { props[:fastest_response_measurement_timeout_sec] = 0 }

      it 'leaves the read timeout to the driver dialect defaults' do
        expect(settings.driver_props.key?(:read_timeout)).to be(false)
      end
    end

    context 'with an inherited read_timeout smaller than the measurement timeout on a non-PostgreSQL driver' do
      before { driver_props[:read_timeout] = 2 }

      it 'keeps the tighter inherited value' do
        expect(settings.driver_props[:read_timeout]).to eq(2)
      end
    end

    context 'with an inherited read_timeout larger than the measurement timeout on a non-PostgreSQL driver' do
      before { driver_props[:read_timeout] = 30 }

      it 'tightens it to the measurement timeout' do
        expect(settings.driver_props[:read_timeout]).to eq(10.0)
      end
    end

    context 'with an inherited read_timeout given as a string on a non-PostgreSQL driver' do
      before { driver_props[:read_timeout] = '30' }

      it 'compares it numerically and tightens it to the measurement timeout' do
        expect(settings.driver_props[:read_timeout]).to eq(10.0)
      end
    end

    context 'with a measurement timeout of zero on a PostgreSQL driver' do
      before do
        allow(driver_dialect).to receive(:query_timeout_property).and_return(%i[wrapper_props pg_query_timeout_sec])
        props[:fastest_response_measurement_timeout_sec] = 0
      end

      it 'leaves pg_query_timeout_sec to the monitoring default' do
        expect(settings.wrapper_props.key?(:pg_query_timeout_sec)).to be(false)
      end
    end

    context 'with an inherited pg_query_timeout_sec smaller than the measurement timeout on a PostgreSQL driver' do
      before do
        allow(driver_dialect).to receive(:query_timeout_property).and_return(%i[wrapper_props pg_query_timeout_sec])
        wrapper_props[:pg_query_timeout_sec] = 2
      end

      it 'keeps the tighter inherited value' do
        expect(settings.wrapper_props[:pg_query_timeout_sec]).to eq(2)
      end
    end

    context 'with a PostgreSQL driver' do
      before { allow(driver_dialect).to receive(:query_timeout_property).and_return(%i[wrapper_props pg_query_timeout_sec]) }

      it 'applies the timeout as pg_query_timeout_sec, not as a driver read timeout' do
        expect([settings.wrapper_props[:pg_query_timeout_sec], settings.driver_props.key?(:read_timeout)]).to eq([10.0, false])
      end
    end

    context 'with a PostgreSQL driver and an explicit frt_monitoring_pg_query_timeout_sec' do
      before do
        allow(driver_dialect).to receive(:query_timeout_property).and_return(%i[wrapper_props pg_query_timeout_sec])
        prefixed_wrapper_config[property_definition::FRT_MONITORING_PREFIX] = Concurrent::Map.new.tap { |m| m[:pg_query_timeout_sec] = 3 }
      end

      it 'keeps the explicit value' do
        expect(settings.wrapper_props[:pg_query_timeout_sec]).to eq(3)
      end
    end

    context 'when the plugin is created' do
      it "asks the driver dialect to apply its monitoring defaults to the monitor's driver props" do
        plugin

        expect(driver_dialect).to have_received(:apply_monitoring_defaults).with(settings.driver_props)
      end
    end

    context 'with a custom measurement interval' do
      before { props[:fastest_response_measurement_interval_sec] = 12.5 }

      it 'passes the interval to the monitors' do
        expect(settings.interval_sec).to eq(12.5)
      end
    end
  end

  describe '#connect' do
    [true, false].each do |initial|
      context "when it is #{initial ? 'the initial' : 'a later'} connection" do
        it "returns the pipeline's connection and ensures the cluster's monitor, so a reconnect restarts one that exited" do
          result = plugin.connect(host_info, {}, initial, pipeline_callable)

          expect(result).to equal(connection)
          expect(monitor_class).to have_received(:ensure_monitor).with(service_container, 'cluster-1', settings).once
        end
      end
    end

    context 'when it is the initial connection' do
      it 'starts the monitor only after the pipeline has returned' do
        order = []
        allow(monitor_class).to receive(:ensure_monitor) { order << :monitor }
        callable = lambda {
          order << :pipeline
          connection
        }

        plugin.connect(host_info, {}, true, callable)

        expect(order).to eq(%i[pipeline monitor])
      end

      it 'records activity' do
        allow(selector).to receive(:touch).and_call_original

        plugin.connect(host_info, {}, true, pipeline_callable)

        expect(selector).to have_received(:touch)
      end
    end

    context 'when starting the monitor raises' do
      it 'still returns the connection, and tries again on the next connection' do
        allow(monitor_class).to receive(:ensure_monitor).and_invoke(->(*) { raise StandardError, 'boom' }, ->(*) {})

        results = [true, false].map { |initial| plugin.connect(host_info, {}, initial, pipeline_callable) }

        expect(results).to eq([connection, connection])
        expect(monitor_class).to have_received(:ensure_monitor).twice
      end
    end

    context 'when a connection is made' do
      it 'records the connection as open, which keeps the monitor running' do
        plugin.connect(host_info, {}, true, pipeline_callable)

        expect(selector.connections_open?('cluster-1')).to be(true)
      end

      it 'records a reconnect of the same connection once' do
        2.times { plugin.connect(host_info, {}, false, pipeline_callable) }
        plugin.execute('connection.close', -> {})

        expect(selector.connections_open?('cluster-1')).to be(false)
      end
    end

    context 'when the connection is closed' do
      it 'records the connection as closed and still runs the close' do
        plugin.connect(host_info, {}, true, pipeline_callable)
        closed = false

        plugin.execute('connection.close', -> { closed = true })

        expect(closed).to be(true)
        expect(selector.connections_open?('cluster-1')).to be(false)
      end

      it 'records it as closed even when the close raises' do
        plugin.connect(host_info, {}, true, pipeline_callable)

        expect { plugin.execute('connection.close', -> { raise 'boom' }) }.to raise_error('boom')
        expect(selector.connections_open?('cluster-1')).to be(false)
      end

      it 'keeps other connections of the cluster open' do
        other = described_class.new(service_container, props)
        plugin.connect(host_info, {}, true, pipeline_callable)
        other.connect(host_info, {}, true, pipeline_callable)

        plugin.execute('connection.close', -> {})

        expect(selector.connections_open?('cluster-1')).to be(true)
      end
    end

    context 'when the plugin is garbage collected without its connection being closed' do
      it 'releases its connection' do
        plugin.connect(host_info, {}, true, pipeline_callable)
        release = described_class.release_when_collected('cluster-1', plugin.instance_variable_get(:@token))

        release.call(0)

        expect(selector.connections_open?('cluster-1')).to be(false)
      end
    end

    context 'when the pipeline raises' do
      let(:failing) { -> { raise StandardError, 'connect failed' } }

      it 'propagates the error, starting no monitor and recording no open connection' do
        expect { plugin.connect(host_info, {}, true, failing) }.to raise_error(StandardError, 'connect failed')
        expect(monitor_class).not_to have_received(:ensure_monitor)
        expect(selector.connections_open?('cluster-1')).to be(false)
      end
    end
  end
end
