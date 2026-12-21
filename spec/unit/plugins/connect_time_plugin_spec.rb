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

require_relative '../../spec_helper'
require 'aws_advanced_ruby_driver_wrapper/plugins/connect_time_plugin'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'

RSpec.describe AwsAdvancedRubyDriverWrapper::Plugins::ConnectTimePlugin do
  subject(:plugin) { described_class.new(nil, {}) }

  let(:host_info) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'db.cluster-xyz.us-east-1.rds.amazonaws.com', port: 5432) }
  let(:connection) { Object.new }
  let(:logger) { instance_double(Logger, debug: nil) }

  # Each connection attempt reads the monotonic clock once before and once after the pipeline call.
  def stub_clock(*readings_ns)
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :nanosecond).and_return(*readings_ns)
  end

  def connect(pipeline_callable = -> { connection })
    plugin.connect(host_info, {}, true, pipeline_callable)
  end

  def internal_connect(pipeline_callable = -> { connection })
    plugin.internal_connect(host_info, {}, {}, false, pipeline_callable)
  end

  before do
    described_class.reset_connect_time
    allow(plugin).to receive(:logger).and_return(logger)
  end

  after { described_class.reset_connect_time }

  it 'subscribes to connect and internal_connect only' do
    expect(plugin.subscribed_methods).to eq(Set['connect', 'internal_connect'])
  end

  %i[connect internal_connect].each do |method_name|
    describe "##{method_name}" do
      it 'returns the connection the pipeline opened' do
        expect(send(method_name)).to be(connection)
      end

      it 'adds the time the pipeline took to the total' do
        stub_clock(1_000, 3_501_000)

        send(method_name)

        expect(described_class.total_connect_time_ns).to eq(3_500_000)
      end

      it 'logs the time the pipeline took in nanoseconds and milliseconds' do
        stub_clock(1_000, 3_501_000)
        messages = []
        allow(logger).to receive(:debug) { |&block| messages << block.call }

        send(method_name)

        expect(messages).to eq(['Connected in 3500000 nanos (3 ms).'])
      end

      it 'does not add the time of an attempt that raises, and raises the error unchanged' do
        error = RuntimeError.new('connection refused')

        expect { send(method_name, -> { raise error }) }.to raise_error(error)
        expect(described_class.total_connect_time_ns).to eq(0)
      end
    end
  end

  it 'adds up the time of every connection, through connect and internal_connect alike' do
    stub_clock(0, 2_000, 10_000, 15_000)

    connect
    internal_connect

    expect(described_class.total_connect_time_ns).to eq(7_000)
  end

  it 'shares the total across plugin instances' do
    stub_clock(0, 2_000, 10_000, 15_000)

    connect
    other = described_class.new(nil, {})
    allow(other).to receive(:logger).and_return(logger)
    other.connect(host_info, {}, true, -> { connection })

    expect(described_class.total_connect_time_ns).to eq(7_000)
  end

  it 'resets the total to zero' do
    stub_clock(0, 2_000)
    connect

    described_class.reset_connect_time

    expect(described_class.total_connect_time_ns).to eq(0)
  end

  # A plugin that retries on another host opens a connection from inside its own connect, and that
  # attempt passes through this plugin again.
  it 'adds the time of a connection opened inside another connection attempt only once' do
    stub_clock(0, 1_000, 4_000, 10_000)

    connect(-> { internal_connect })

    expect(described_class.total_connect_time_ns).to eq(10_000)
  end

  it 'logs a connection opened inside another connection attempt as well' do
    stub_clock(0, 1_000, 4_000, 10_000)
    messages = []
    allow(logger).to receive(:debug) { |&block| messages << block.call }

    connect(-> { connect })

    expect(messages).to eq(['Connected in 3000 nanos (0 ms).', 'Connected in 10000 nanos (0 ms).'])
  end

  it 'adds the time of the next connection after a nested attempt raised' do
    stub_clock(0, 1_000, 5_000, 7_000)
    error = RuntimeError.new('connection refused')

    expect { connect(-> { connect(-> { raise error }) }) }.to raise_error(error)
    connect

    expect(described_class.total_connect_time_ns).to eq(2_000)
  end
end
