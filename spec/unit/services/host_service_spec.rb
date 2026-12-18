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
require 'aws_advanced_ruby_driver_wrapper/services/host_service'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/host/host_role'
require 'aws_advanced_ruby_driver_wrapper/host/random_host_selector'
require 'aws_advanced_ruby_driver_wrapper/host/fastest_response_selector'
require 'aws_advanced_ruby_driver_wrapper/errors'

RSpec.describe AwsAdvancedRubyDriverWrapper::Services::HostService do
  let(:host_permissions) do
    instance_double('HostPermissions', allowed_host_ids: [], blocked_host_ids: [], required_role: nil)
  end

  let(:storage_service) { instance_double('StorageService') }

  let(:dialect) { instance_double('Dialect') }
  let(:dialect_service) { instance_double('DialectService', db_dialect: dialect) }

  before { allow(dialect_service).to receive(:with_query_timeout) { |_conn, **_opts, &block| block.call } }

  let(:wrapper_props) { {} }
  let(:connection_service) { instance_double('ConnectionService', wrapper_props: wrapper_props) }

  let(:event_publisher) { instance_double('EventPublisher', publish: nil) }

  let(:service_container) do
    instance_double('ServiceContainer', storage_service: storage_service, dialect_service: dialect_service,
                                        connection_service: connection_service, event_publisher: event_publisher)
  end

  let(:service) { described_class.new(service_container) }

  let(:writer) do
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
      host: 'writer-host',
      port: 5432,
      role: AwsAdvancedRubyDriverWrapper::Host::HostRole::WRITER,
      id: 'writer-id'
    )
  end

  let(:reader) do
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
      host: 'reader-host',
      port: 5432,
      role: AwsAdvancedRubyDriverWrapper::Host::HostRole::READER,
      id: 'reader-id'
    )
  end

  let(:hosts) { [writer, reader] }

  describe '#select_host' do
    context 'with a default strategy' do
      it 'delegates to the registered selector' do
        result = service.select_host([reader], AwsAdvancedRubyDriverWrapper::Host::HostRole::READER, 'random')
        expect(result).to eq(reader)
      end
    end

    context 'with the round_robin strategy' do
      after { AwsAdvancedRubyDriverWrapper::Host::RoundRobinHostSelector.clear_cache }

      let(:other_reader) do
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: 'reader-host-2', port: 5432, role: AwsAdvancedRubyDriverWrapper::Host::HostRole::READER, id: 'reader-id-2'
        )
      end

      def select_readers(count, props = nil)
        Array.new(count) do
          service.select_host([reader, other_reader], AwsAdvancedRubyDriverWrapper::Host::HostRole::READER, 'round_robin', props)
        end
      end

      it 'applies the weights in the connection wrapper properties when no properties are given' do
        wrapper_props[:round_robin_host_weight_pairs] = 'reader-id:2'

        expect(select_readers(3)).to eq([reader, reader, other_reader])
      end

      it 'prefers the given properties over the connection wrapper properties' do
        wrapper_props[:round_robin_host_weight_pairs] = 'reader-id:2'

        expect(select_readers(2, { round_robin_host_weight_pairs: 'reader-id:1' })).to eq([reader, other_reader])
      end
    end

    context 'without a connection service' do
      let(:connection_service) { nil }

      it 'hands the selector no properties' do
        selector = instance_double('CustomSelector')
        expect(selector).to receive(:select_host).with([reader], nil, nil).and_return(reader)
        described_class.register_host_selector('custom', selector)

        expect(service.select_host([reader], nil, 'custom')).to eq(reader)
      ensure
        described_class.reset_host_selectors
      end
    end

    context 'with an unknown strategy' do
      it 'raises an error' do
        expect { service.select_host(hosts, nil, 'nonexistent') }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /Unsupported host selection strategy/)
      end
    end

    context 'with surrounding whitespace, newlines, or mixed case' do
      it 'normalizes the strategy before lookup' do
        [' random', 'random ', "random\n", "\tRANDOM\n", 'Random'].each do |strategy|
          result = service.select_host([reader], AwsAdvancedRubyDriverWrapper::Host::HostRole::READER, strategy)
          expect(result).to eq(reader)
        end
      end

      it 'still reports the original (un-normalized) value when the strategy is unknown' do
        expect { service.select_host(hosts, nil, " incorrect\n") }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /Unsupported host selection strategy: ' incorrect/)
      end
    end
  end

  describe '.validate_strategy!' do
    after { described_class.reset_host_selectors }

    it 'accepts a built-in strategy in any casing' do
      expect { described_class.validate_strategy!('Random') }.not_to raise_error
    end

    it 'accepts a registered custom strategy' do
      described_class.register_host_selector('custom', instance_double('CustomSelector'))
      expect { described_class.validate_strategy!('custom') }.not_to raise_error
    end

    it 'raises an error for an unknown strategy' do
      expect { described_class.validate_strategy!('randon') }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /Unsupported host selection strategy: 'randon'/)
    end

    it 'checks a selector that validates props against the given props' do
      selector = instance_double('PropsSelector')
      allow(selector).to receive(:validate_props!)
      described_class.register_host_selector('needs_props', selector)
      props = { wrapper_plugins: 'failover' }

      described_class.validate_strategy!('needs_props', props)

      expect(selector).to have_received(:validate_props!).with(props)
    end

    it 'raises for fastest_response when the props do not enable the fastest_response plugin' do
      expect { described_class.validate_strategy!('fastest_response', { wrapper_plugins: 'failover' }) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /requires the 'fastest_response' plugin/)
    end

    it 'does not check the plugin when no props are given' do
      expect { described_class.validate_strategy!('fastest_response') }.not_to raise_error
    end

    it 'lists the registered strategies and how to register a custom one' do
      described_class.register_host_selector('least_lag', instance_double('CustomSelector'))

      expect { described_class.validate_strategy!('randon') }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError,
                        /Registered strategies: fastest_response, least_lag, random, round_robin\..*HostService\.register_host_selector/)
    end
  end

  describe '.register_host_selector' do
    # The registry is per process, so a strategy registered by one example would leak into the next.
    after { described_class.reset_host_selectors }

    it 'makes a new strategy available for selection' do
      custom_selector = instance_double('CustomSelector')
      allow(custom_selector).to receive(:select_host).and_return(reader)

      described_class.register_host_selector('custom', custom_selector)
      result = service.select_host(hosts, nil, 'custom')

      expect(result).to eq(reader)
    end

    it 'shares the registered strategy with other HostService instances' do
      custom_selector = instance_double('CustomSelector')
      allow(custom_selector).to receive(:select_host).and_return(reader)

      described_class.register_host_selector('custom', custom_selector)
      other_service = described_class.new(service_container)

      expect(other_service.select_host(hosts, nil, 'custom')).to eq(reader)
    end

    it 'finds a strategy registered with mixed case by any casing' do
      custom_selector = instance_double('CustomSelector')
      allow(custom_selector).to receive(:select_host).and_return(reader)

      described_class.register_host_selector('LeastLag', custom_selector)

      expect(service.select_host(hosts, nil, 'LeastLag')).to eq(reader)
      expect(service.select_host(hosts, nil, 'leastlag')).to eq(reader)
    end

    it 'raises an error when overriding a default strategy with different casing' do
      custom_selector = instance_double('CustomSelector')

      expect { described_class.register_host_selector('Random', custom_selector) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /Cannot override default host selection strategy/)
    end

    it 'raises an error when overriding the round_robin strategy' do
      expect { described_class.register_host_selector('Round_Robin', instance_double('CustomSelector')) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /Cannot override default host selection strategy/)
    end

    it 'raises an error when overriding a default strategy' do
      custom_selector = instance_double('CustomSelector')

      expect { described_class.register_host_selector('random', custom_selector) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /Cannot override default host selection strategy/)
    end
  end

  describe '#hosts' do
    let(:mock_connection_service) { instance_double('ConnectionService', current_host_info: writer, initial_host_info: writer) }

    before do
      service.instance_variable_set(:@all_hosts, hosts)
      allow(service_container).to receive(:connection_service).and_return(mock_connection_service)
      allow(storage_service).to receive(:get_if_registered).with(:custom_endpoint_allowed_blocked, writer.url).and_return(nil)
    end

    context 'with no filtering rules' do
      it 'returns all hosts' do
        expect(service.hosts).to eq(hosts)
      end
    end
  end

  describe '#set_availability' do
    before do
      service.instance_variable_set(:@all_hosts, hosts)
    end

    it 'updates availability when matched by id' do
      service.set_availability(writer, :unavailable)
      expect(writer.raw_availability).to eq(:unavailable)
    end

    it 'updates availability when matched by host name (case-insensitive)' do
      lookup_host = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
        host: 'READER-HOST',
        port: 5432,
        id: 'different-id'
      )
      service.set_availability(lookup_host, :unavailable)
      expect(reader.raw_availability).to eq(:unavailable)
    end

    it 'does nothing when no matching host is found' do
      unknown_host = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
        host: 'unknown-host',
        port: 5432,
        id: 'unknown-id'
      )
      expect { service.set_availability(unknown_host, :unavailable) }.not_to raise_error
    end
  end

  describe '#refresh_host_list' do
    let(:host_list_provider) { instance_double('HostListProvider') }

    before do
      service.host_list_provider = host_list_provider
      service.instance_variable_set(:@all_hosts, [writer])
    end

    it 'updates the host list when the provider returns new hosts' do
      allow(host_list_provider).to receive(:refresh).and_return(hosts)
      service.refresh_host_list
      expect(service.all_hosts).to eq(hosts)
    end

    it 'does nothing when the provider returns nil' do
      allow(host_list_provider).to receive(:refresh).and_return(nil)
      service.refresh_host_list
      expect(service.all_hosts).to eq([writer])
    end

    it 'does nothing when the provider returns the same hosts' do
      allow(host_list_provider).to receive(:refresh).and_return([writer])
      service.refresh_host_list
      expect(service.all_hosts).to eq([writer])
    end

    it 'publishes a host list changed event for the cluster when the hosts change' do
      wrapper_props[:cluster_id] = 'cluster-1'
      allow(host_list_provider).to receive(:refresh).and_return(hosts)

      service.refresh_host_list

      expect(event_publisher).to have_received(:publish)
        .with(AwsAdvancedRubyDriverWrapper::Utils::Events::HostListChangedEvent.new(cluster_id: 'cluster-1')).once
    end

    it 'publishes nothing when the hosts are unchanged' do
      allow(host_list_provider).to receive(:refresh).and_return([writer])

      service.refresh_host_list

      expect(event_publisher).not_to have_received(:publish)
    end

    it 'still updates the host list when publishing raises' do
      allow(event_publisher).to receive(:publish).and_raise(StandardError, 'boom')
      allow(host_list_provider).to receive(:refresh).and_return(hosts)

      expect { service.refresh_host_list }.not_to raise_error
      expect(service.all_hosts).to eq(hosts)
    end
  end

  describe '#force_refresh_host_list?' do
    let(:host_list_provider) { instance_double('HostListProvider') }

    before do
      service.host_list_provider = host_list_provider
      service.instance_variable_set(:@all_hosts, [writer])
    end

    it 'updates the host list when the provider returns new hosts' do
      allow(host_list_provider).to receive(:force_refresh).with(false, 5.0).and_return(hosts)
      service.force_refresh_host_list?
      expect(service.all_hosts).to eq(hosts)
    end

    it 'passes verify_writer and timeout_sec to the provider' do
      allow(host_list_provider).to receive(:force_refresh).with(true, 3.0).and_return(hosts)
      service.force_refresh_host_list?(verify_writer: true, timeout_sec: 3.0)
      expect(service.all_hosts).to eq(hosts)
    end

    it 'does nothing when the provider returns nil' do
      allow(host_list_provider).to receive(:force_refresh).with(false, 5.0).and_return(nil)
      service.force_refresh_host_list?
      expect(service.all_hosts).to eq([writer])
    end

    it 'publishes a host list changed event, with the default cluster id, when the hosts change' do
      allow(host_list_provider).to receive(:force_refresh).with(false, 5.0).and_return(hosts)

      service.force_refresh_host_list?

      expect(event_publisher).to have_received(:publish)
        .with(AwsAdvancedRubyDriverWrapper::Utils::Events::HostListChangedEvent.new(cluster_id: '1')).once
    end

    it 'publishes nothing when the hosts are unchanged' do
      allow(host_list_provider).to receive(:force_refresh).with(false, 5.0).and_return([writer])

      service.force_refresh_host_list?

      expect(event_publisher).not_to have_received(:publish)
    end
  end

  describe '#identify_host' do
    let(:host_list_provider) { instance_double('HostListProvider') }
    let(:connection) { instance_double('Connection') }

    before do
      service.host_list_provider = host_list_provider
    end

    it 'returns the host matching the queried id' do
      allow(dialect).to receive(:instance_identity).with(connection).and_return(['reader-id', nil])
      allow(host_list_provider).to receive(:refresh).and_return(hosts)

      result = service.identify_host(connection)
      expect(result).to eq(reader)
    end

    it 'bounds the identity query without closing the connection on timeout' do
      expect(dialect_service).to receive(:with_query_timeout).with(connection, close_on_timeout: false).and_yield
      allow(dialect).to receive(:instance_identity).with(connection).and_return(['reader-id', nil])
      allow(host_list_provider).to receive(:refresh).and_return(hosts)

      expect(service.identify_host(connection)).to eq(reader)
    end

    it 'returns nil when instance_identity returns nil' do
      allow(dialect).to receive(:instance_identity).with(connection).and_return([nil, nil])
      allow(host_list_provider).to receive(:refresh).and_return(hosts)

      result = service.identify_host(connection)
      expect(result).to be_nil
    end
  end

  describe 'fastest_response strategy' do
    let(:fastest_response_selector) { AwsAdvancedRubyDriverWrapper::Host::FastestResponseSelector }

    before { fastest_response_selector.clear_cache }

    after do
      fastest_response_selector.clear_cache
      described_class.reset_host_selectors
    end

    context 'when the strategy is fastest_response' do
      let(:other_reader) do
        AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
          host: 'other-reader', port: 5432, role: AwsAdvancedRubyDriverWrapper::Host::HostRole::READER, id: 'other-reader-id'
        )
      end

      it 'resolves the default selector' do
        expect(described_class.host_selector('fastest_response')).to be_a(fastest_response_selector)
      end

      it 'resolves the name case-insensitively' do
        expect(described_class.host_selector('Fastest_Response')).not_to be_nil
      end

      it 'selects the host with the lowest response time' do
        fastest_response_selector.record('reader-host', 2.0, ttl_sec: 60)
        fastest_response_selector.record('other-reader', 9.0, ttl_sec: 60)

        result = service.select_host([reader, other_reader], AwsAdvancedRubyDriverWrapper::Host::HostRole::READER, 'fastest_response',
                                     { wrapper_plugins: 'failover,fastest_response' })

        expect(result).to eq(reader)
      end
    end

    context 'when registering a selector named fastest_response' do
      it 'raises because it is a default strategy' do
        expect { described_class.register_host_selector('fastest_response', double) }
          .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /Cannot override default/)
      end
    end

    context 'given reset_host_selectors was called' do
      it 'still resolves fastest_response' do
        described_class.reset_host_selectors

        expect(described_class.host_selector('fastest_response')).not_to be_nil
      end
    end
  end
end
