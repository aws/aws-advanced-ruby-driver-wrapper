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

# frozen_string_literal: true

require_relative '../../../spec_helper'
require 'aws_advanced_ruby_driver_wrapper/plugins/blue_green/status_monitor'
require 'aws_advanced_ruby_driver_wrapper/plugins/blue_green/role'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'concurrent'

RSpec.describe AwsAdvancedRubyDriverWrapper::Plugins::BlueGreen::StatusMonitor, :blue_green do
  let(:bg) { AwsAdvancedRubyDriverWrapper::Plugins::BlueGreen }

  let(:driver_dialect)    { double('driver_dialect', close_connection: nil) }
  let(:dialect_service)   { double('dialect_service', driver_dialect: driver_dialect) }
  let(:plugin_manager)    { double('plugin_manager', iam_token_plugin_in_use?: false) }
  let(:service_container) { double('service_container', dialect_service: dialect_service, plugin_manager: plugin_manager) }
  let(:initial_host)      { host_info('writer.cluster-abc.us-east-1.rds.amazonaws.com') }
  let(:monitor) do
    described_class.new(
      bg::Role::SOURCE,
      'bgd-001',
      initial_host,
      service_container,
      monitoring_driver_props: {},
      status_check_interval_map: {},
      on_change_func: nil
    )
  end

  before { monitor.instance_variable_get(:@start_ip_addresses_by_host_map)['h'] = '1.2.3.4' }

  describe '#try_connect_on_all_instances' do
    context 'when a future connects before the timeout' do
      let(:conn) { double('connection') }

      before { allow(plugin_manager).to receive(:internal_connect).and_return(conn) }

      it 'returns the winning connection' do
        expect(monitor.try_connect_on_all_instances(initial_host)).to eq(conn)
      end
    end

    context 'when no future connects before the timeout' do
      before { allow(plugin_manager).to receive(:internal_connect).and_return(nil) }

      it 'returns nil' do
        expect(monitor.try_connect_on_all_instances(initial_host)).to be_nil
      end
    end

    context 'when a future connects after the timeout' do
      let(:conn)        { double('connection') }
      let(:go_latch)    { Concurrent::Event.new }
      let(:close_latch) { Concurrent::Event.new }

      before do
        stub_const('AwsAdvancedRubyDriverWrapper::Plugins::BlueGreen::StatusMonitor::TERMINATION_TIMEOUT_SEC', 0.0)
        allow(plugin_manager).to receive(:internal_connect) do
          go_latch.wait
          conn
        end
        allow(driver_dialect).to receive(:close_connection) { close_latch.set }
      end

      it 'closes the late connection and returns nil' do
        result = monitor.try_connect_on_all_instances(initial_host)
        go_latch.set
        close_latch.wait(1.0)
        expect(result).to be_nil
        expect(driver_dialect).to have_received(:close_connection).with(conn)
      end
    end
  end
end
