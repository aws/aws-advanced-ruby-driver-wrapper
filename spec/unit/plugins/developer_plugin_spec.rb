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
require 'aws_advanced_ruby_driver_wrapper/plugins/dev/developer_plugin'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'

RSpec.describe AwsAdvancedRubyDriverWrapper::Plugins::Dev::DeveloperPlugin do
  subject(:plugin) { described_class.new(nil, {}) }

  let(:simulator) { AwsAdvancedRubyDriverWrapper::Plugins::Dev::ExceptionSimulator }
  let(:host_info) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'db.cluster-xyz.us-east-1.rds.amazonaws.com', port: 5432) }
  let(:driver_props) { { user: 'user' } }
  let(:query) { 'connection.query' }
  let(:connection) { Object.new }
  let(:pipeline_callable) { -> { connection } }

  after { simulator.reset }

  def execute(method_name = query, *args, **kwargs)
    plugin.execute(method_name, pipeline_callable, *args, **kwargs)
  end

  def connect(is_initial_connection: true)
    plugin.connect(host_info, driver_props, is_initial_connection, pipeline_callable)
  end

  def internal_connect
    plugin.internal_connect(host_info, driver_props, {}, false, pipeline_callable)
  end

  it 'subscribes to every method' do
    expect(plugin.subscribed_methods).to eq(Set['*'])
  end

  describe '#execute' do
    it 'runs the call when nothing is queued' do
      expect(execute).to be(connection)
    end

    it 'raises the queued exception once, without running the call, then runs calls again' do
      error = RuntimeError.new('simulated')
      simulator.raise_exception_on_next_call(error)
      called = false
      callable = lambda {
        called = true
        connection
      }

      expect { plugin.execute(query, callable) }.to raise_error(error)
      expect(called).to be false
      expect(execute).to be(connection)
    end

    it 'raises an exception queued for every method with the wildcard' do
      error = RuntimeError.new('simulated')
      simulator.raise_exception_on_next_call(error, method_name: '*')

      expect { execute('connection.exec') }.to raise_error(error)
      expect(execute('connection.exec')).to be(connection)
    end

    it 'raises an exception queued for a method name only from that method' do
      error = RuntimeError.new('simulated')
      simulator.raise_exception_on_next_call(error, method_name: 'connection.ping')

      expect(execute(query)).to be(connection)
      expect { execute('connection.ping') }.to raise_error(error)
      expect(execute('connection.ping')).to be(connection)
    end

    it 'raises an exception given as a class' do
      simulator.raise_exception_on_next_call(IOError)

      expect { execute }.to raise_error(IOError)
    end

    it 'matches a method given as a RubyMethod constant' do
      error = RuntimeError.new('simulated')
      simulator.raise_exception_on_next_call(error, method_name: AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_QUERY)

      expect { execute(query) }.to raise_error(error)
    end

    it 'raises an instance of the exception class the method callback returns' do
      simulator.method_callback = ->(*) { IOError }

      expect { execute }.to raise_error(IOError)
    end

    it 'raises a TypeError naming the callback when the method callback returns something else' do
      simulator.method_callback = ->(*) { true }

      expect { execute }.to raise_error(TypeError, /method_callback must return/)
    end

    it 'raises the exception the method callback returns, with the call name and arguments' do
      error = RuntimeError.new('simulated')
      received = []
      simulator.method_callback = lambda do |method_name, *args, **kwargs|
        received << [method_name, args, kwargs]
        error if method_name == query
      end

      expect { execute(query, 'SELECT 1', as: :array) }.to raise_error(error)
      expect(execute('connection.ping')).to be(connection)
      expect(received).to eq([[query, ['SELECT 1'], { as: :array }], ['connection.ping', [], {}]])
    end

    it 'runs the call when the method callback returns nil or false' do
      simulator.method_callback = ->(*) {}
      expect(execute).to be(connection)

      simulator.method_callback = ->(*) { false }
      expect(execute).to be(connection)
    end

    it 'keeps the method callback after it raises' do
      error = RuntimeError.new('simulated')
      simulator.method_callback = ->(*) { error }

      2.times { expect { execute }.to raise_error(error) }
    end

    it 'does not consult the method callback while an exception is queued for another method' do
      callback = ->(*) { raise 'callback should not be called' }
      simulator.method_callback = callback
      simulator.raise_exception_on_next_call(RuntimeError.new('simulated'), method_name: 'connection.ping')

      expect(execute(query)).to be(connection)
    end

    it 'does not raise an exception queued for connections' do
      simulator.raise_exception_on_next_connect(RuntimeError.new('simulated'))

      expect(execute).to be(connection)
    end
  end

  describe '#connect' do
    it 'opens the connection when nothing is queued' do
      expect(connect).to be(connection)
    end

    it 'raises the queued exception once, without opening the connection, then connects again' do
      error = RuntimeError.new('simulated')
      simulator.raise_exception_on_next_connect(error)
      called = false
      callable = lambda {
        called = true
        connection
      }

      expect { plugin.connect(host_info, driver_props, true, callable) }.to raise_error(error)
      expect(called).to be false
      expect(connect).to be(connection)
    end

    it 'raises the exception the connect callback returns, with the host, properties and whether it is the initial connection' do
      error = RuntimeError.new('simulated')
      received = []
      simulator.connect_callback = lambda do |host, props, is_initial_connection|
        received << [host, props, is_initial_connection]
        error if is_initial_connection
      end

      expect { connect(is_initial_connection: true) }.to raise_error(error)
      expect(connect(is_initial_connection: false)).to be(connection)
      expect(received).to eq([[host_info, driver_props, true], [host_info, driver_props, false]])
    end

    it 'raises a TypeError naming the callback when the connect callback returns something else' do
      simulator.connect_callback = ->(*) { 'boom' }

      expect { connect }.to raise_error(TypeError, /connect_callback must return/)
    end

    it 'opens the connection when the connect callback returns nil' do
      simulator.connect_callback = ->(*) {}

      expect(connect).to be(connection)
    end

    it 'does not raise an exception queued for calls' do
      simulator.raise_exception_on_next_call(RuntimeError.new('simulated'))

      expect(connect).to be(connection)
    end
  end

  describe '#internal_connect' do
    it 'raises the queued connect exception once' do
      error = RuntimeError.new('simulated')
      simulator.raise_exception_on_next_connect(error)

      expect { internal_connect }.to raise_error(error)
      expect(internal_connect).to be(connection)
    end

    it 'raises the exception the connect callback returns' do
      error = RuntimeError.new('simulated')
      simulator.connect_callback = ->(_host, _props, is_initial_connection) { error unless is_initial_connection }

      expect { internal_connect }.to raise_error(error)
    end
  end
end

RSpec.describe AwsAdvancedRubyDriverWrapper::Plugins::Dev::ExceptionSimulator do
  after { described_class.reset }

  it 'rejects a value that is not an exception' do
    expect { described_class.raise_exception_on_next_connect('boom') }.to raise_error(ArgumentError)
    expect { described_class.raise_exception_on_next_call(String) }.to raise_error(ArgumentError)
  end

  it 'instantiates an exception class when it is queued, so one that needs arguments fails there' do
    needs_arguments = Class.new(StandardError) do
      def initialize(message, code)
        super("#{message} (#{code})")
      end
    end

    expect { described_class.raise_exception_on_next_call(needs_arguments) }.to raise_error(ArgumentError)
    expect { described_class.raise_exception_on_next_connect(needs_arguments) }.to raise_error(ArgumentError)
    expect(described_class.call_exception('connection.query', [], {})).to be_nil
  end

  it 'hands out a queued exception class as an instance' do
    described_class.raise_exception_on_next_connect(IOError)

    expect(described_class.connect_exception(nil, {}, true)).to be_an_instance_of(IOError)
  end

  it 'rejects an empty method name' do
    expect { described_class.raise_exception_on_next_call(RuntimeError.new, method_name: '') }.to raise_error(ArgumentError)
    expect { described_class.raise_exception_on_next_call(RuntimeError.new, method_name: nil) }.to raise_error(ArgumentError)
  end

  it 'rejects a callback that does not respond to call' do
    expect { described_class.connect_callback = 'not callable' }.to raise_error(ArgumentError)
    expect { described_class.method_callback = 'not callable' }.to raise_error(ArgumentError)
  end

  it 'replaces a queued exception with the one queued after it' do
    first = RuntimeError.new('first')
    second = RuntimeError.new('second')
    described_class.raise_exception_on_next_call(first)
    described_class.raise_exception_on_next_call(second, method_name: 'connection.ping')

    expect(described_class.call_exception('connection.query', [], {})).to be_nil
    expect(described_class.call_exception('connection.ping', [], {})).to be(second)
  end

  it 'forgets queued exceptions and callbacks on reset' do
    described_class.raise_exception_on_next_connect(RuntimeError.new)
    described_class.raise_exception_on_next_call(RuntimeError.new)
    described_class.connect_callback = ->(*) { RuntimeError.new }
    described_class.method_callback = ->(*) { RuntimeError.new }

    described_class.reset

    expect(described_class.connect_exception(nil, {}, true)).to be_nil
    expect(described_class.call_exception('connection.query', [], {})).to be_nil
  end

  it 'hands a queued exception to only one of several threads' do
    described_class.raise_exception_on_next_call(RuntimeError.new('simulated'))

    results = Array.new(8) { Thread.new { described_class.call_exception('connection.query', [], {}) } }.map(&:value)

    expect(results.compact.length).to eq(1)
  end
end
