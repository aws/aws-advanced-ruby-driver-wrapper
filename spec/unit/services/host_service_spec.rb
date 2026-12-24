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

  # The monotonic clock value that examples stubbing the clock start at.
  let(:clock_start) { 1000.0 }

  # Moves the stubbed monotonic clock to the given number of seconds after the clock start.
  def clock_at(seconds)
    now[0] = clock_start + seconds
  end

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
      id: 'writer-id',
      weight: 7,
      last_update_time: Time.utc(2026, 1, 2, 3, 4, 5)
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

    context 'with the weighted_random strategy' do
      it 'applies the weights in the connection wrapper properties when no properties are given' do
        wrapper_props[:weighted_random_host_weight_pairs] = 'reader-id:0'

        expect { service.select_host([reader], AwsAdvancedRubyDriverWrapper::Host::HostRole::READER, 'Weighted_Random') }
          .to raise_error(ArgumentError, /weighted_random_host_weight_pairs/)
      end

      it 'selects an eligible host' do
        wrapper_props[:weighted_random_host_weight_pairs] = 'reader-id:3'

        expect(service.select_host(hosts, AwsAdvancedRubyDriverWrapper::Host::HostRole::READER, 'weighted_random')).to eq(reader)
      end
    end

    context 'when warning about unmatched host weights' do
      let(:logger) { AwsAdvancedRubyDriverWrapper.logger }
      let(:reader_role) { AwsAdvancedRubyDriverWrapper::Host::HostRole::READER }

      before do
        allow(logger).to receive(:warn)
        service.instance_variable_set(:@all_hosts, hosts)
      end

      after do
        AwsAdvancedRubyDriverWrapper::Host::HostWeightPairs.clear_checked_values
        AwsAdvancedRubyDriverWrapper::Host::RoundRobinHostSelector.clear_cache
      end

      %w[round_robin weighted_random].each do |strategy|
        it "checks the #{strategy} weights against the whole topology, not the hosts selected from" do
          wrapper_props[:"#{strategy}_host_weight_pairs"] = 'writer-id:2,reader-id:3'

          # As in reader failover: only readers, then fewer of them once a candidate has failed.
          service.select_host([reader], reader_role, strategy)
          service.select_host([], reader_role, strategy)

          expect(logger).not_to have_received(:warn)
        end

        it "warns about #{strategy} weights that name a host missing from the topology" do
          wrapper_props[:"#{strategy}_host_weight_pairs"] = 'reader-id:3,reader-id-9:2'

          service.select_host([reader], reader_role, strategy)

          expect(logger).to have_received(:warn).with(/\A#{strategy}_host_weight_pairs .* no effect: reader-id-9\./)
        end
      end

      it 'does not ask a selector without a weight check to check its weights' do
        selector = instance_double('CustomSelector', select_host: reader)
        described_class.register_host_selector('custom', selector)

        expect(service.select_host([reader], reader_role, 'custom')).to eq(reader)
      ensure
        described_class.reset_host_selectors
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
                        /Registered strategies: fastest_response, least_lag, random, round_robin, weighted_random\./)
      expect { described_class.validate_strategy!('randon') }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /HostService\.register_host_selector/)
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

    it 'raises an error when overriding the weighted_random strategy' do
      expect { described_class.register_host_selector('Weighted_Random', instance_double('CustomSelector')) }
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

    it 'does not match hosts by id when neither has one' do
      host_a = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'a', port: '5432')
      host_b = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'b', port: '5432')
      service.instance_variable_set(:@all_hosts, [host_a, host_b])

      service.set_availability(AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'b'), :unavailable)

      expect(host_a.raw_availability).to eq(:available)
      expect(host_b.raw_availability).to eq(:unavailable)
    end

    it 'caches the availability under the matched host URL, which a refresh looks it up by' do
      ip_writer = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: '10.0.0.1', id: 'writer-id')
      service.set_availability(ip_writer, :unavailable)

      refreshed_writer = writer.deep_dup.tap { |h| h.availability = :available }
      service.host_list_provider = instance_double('HostListProvider', refresh: [refreshed_writer])
      service.refresh_host_list

      expect(service.all_hosts.first.availability).to eq(:unavailable)
    end

    it 'keeps the pass-through availability strategy when no strategy is configured' do
      service.set_availability(writer, :unavailable)

      expect(writer.availability_strategy).to be_instance_of(AwsAdvancedRubyDriverWrapper::Host::HostAvailabilityStrategy)
      expect(writer.availability).to eq(:unavailable)
    end
  end

  describe 'with the exponential_backoff host availability strategy' do
    let(:wrapper_props) do
      { default_host_availability_strategy: 'exponential_backoff', host_availability_strategy_initial_backoff_time_sec: 20.0 }
    end
    let(:host_list_provider) { instance_double('HostListProvider') }
    let(:now) { [clock_start] }
    # The provider's hosts, which every connection to the cluster can share.
    let(:topology) { hosts }

    before do
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now.first }
      allow(host_list_provider).to receive(:refresh) { topology }
      service.host_list_provider = host_list_provider
      service.refresh_host_list
    end

    def own_host(svc, name)
      svc.all_hosts.find { |h| h.host == name }
    end

    it 'works on copies of the provider hosts, each with its own strategy' do
      own_writer = own_host(service, writer.host)
      own_reader = own_host(service, reader.host)

      expect(own_writer).not_to be(writer)
      expect(own_writer).to eq(writer)
      expect(own_writer).to have_attributes(id: writer.id, weight: writer.weight, raw_availability: writer.raw_availability,
                                            last_update_time: writer.last_update_time)
      expect(own_writer.availability_strategy)
        .to be_instance_of(AwsAdvancedRubyDriverWrapper::Host::ExponentialBackoffHostAvailabilityStrategy)
      expect(own_writer.availability_strategy).not_to be(own_reader.availability_strategy)
      expect(writer.availability_strategy).to be_instance_of(AwsAdvancedRubyDriverWrapper::Host::HostAvailabilityStrategy)
    end

    it 'reports an unavailable host as available once its backoff period ends' do
      service.set_availability(writer, :unavailable)

      # Marked unavailable once, so the backoff period is the base 20 seconds.
      clock_at(19)
      expect(own_host(service, writer.host).availability).to eq(:unavailable)
      clock_at(21)
      expect(own_host(service, writer.host).availability).to eq(:available)
    end

    it 'does not mark the shared provider hosts' do
      service.set_availability(writer, :unavailable)

      expect(writer.raw_availability).to eq(:available)
    end

    it 'keeps the backoff state of a host across refreshes' do
      service.set_availability(writer, :unavailable)

      clock_at(15)
      service.refresh_host_list
      refreshed_writer = own_host(service, writer.host)
      expect(refreshed_writer.raw_availability).to eq(:unavailable)

      # The refresh neither restarts the backoff period nor counts the failure again.
      clock_at(21)
      expect(refreshed_writer.availability).to eq(:available)
      service.refresh_host_list
      expect(own_host(service, writer.host).availability).to eq(:available)
    end

    it 'doubles the backoff period each time the host is marked unavailable again' do
      service.set_availability(writer, :unavailable)
      # The second failure comes after the first backoff period of 20 seconds.
      clock_at(21)
      service.set_availability(writer, :unavailable)

      # Marked unavailable twice, so the backoff period doubles to 40 seconds from the second failure.
      clock_at(21 + 39)
      expect(own_host(service, writer.host).availability).to eq(:unavailable)
      clock_at(21 + 41)
      expect(own_host(service, writer.host).availability).to eq(:available)
    end

    it 'restarts at the base backoff period once the host is marked available' do
      service.set_availability(writer, :unavailable)
      clock_at(21)
      service.set_availability(writer, :unavailable)
      clock_at(22)
      service.set_availability(writer, :available)
      service.set_availability(writer, :unavailable)

      # Without the reset, this would be the third failure, with a backoff period of 80 seconds.
      clock_at(22 + 19)
      expect(own_host(service, writer.host).availability).to eq(:unavailable)
      clock_at(22 + 21)
      expect(own_host(service, writer.host).availability).to eq(:available)
    end

    context 'with a backoff period longer than the 5 minutes a mark lasts' do
      let(:wrapper_props) { super().merge(host_availability_strategy_initial_backoff_time_sec: 400.0) }

      it 'counts the failed retry that follows the expiry of the mark' do
        service.set_availability(writer, :unavailable)

        # The mark expires before the backoff period of 400 seconds ends, so the host is retried, and fails.
        clock_at(301)
        service.refresh_host_list
        expect(own_host(service, writer.host).availability).to eq(:available)
        service.set_availability(writer, :unavailable)

        # Counted as the second failure, so the backoff period doubles to 800 seconds from the retry, and the host
        # is not retried when the first period ends.
        clock_at(401)
        service.refresh_host_list
        expect(own_host(service, writer.host).availability).to eq(:unavailable)
      end
    end

    it 'starts the backoff when a refresh first shows a host marked unavailable by the topology monitor' do
      clock_at(500)
      writer.availability = :unavailable
      service.refresh_host_list

      # The backoff period of 20 seconds starts at the refresh that first showed the mark.
      clock_at(500 + 19)
      expect(own_host(service, writer.host).availability).to eq(:unavailable)
      service.refresh_host_list
      clock_at(500 + 21)
      expect(own_host(service, writer.host).availability).to eq(:available)
    end

    context 'with another connection with the same settings' do
      let(:other_service) do
        described_class.new(service_container).tap do |svc|
          svc.host_list_provider = host_list_provider
          svc.refresh_host_list
        end
      end

      it 'shares the backoff of each host' do
        other_service.set_availability(writer, :unavailable)
        service.refresh_host_list

        expect(own_host(service, writer.host).availability_strategy).to be(own_host(other_service, writer.host).availability_strategy)
        clock_at(19)
        expect(own_host(service, writer.host).availability).to eq(:unavailable)
        clock_at(21)
        expect(own_host(service, writer.host).availability).to eq(:available)
      end

      it 'counts failures found by both connections at once as one' do
        service.set_availability(writer, :unavailable)
        other_service.set_availability(writer, :unavailable)
        service.refresh_host_list
        other_service.refresh_host_list

        clock_at(21)
        expect(own_host(service, writer.host).availability).to eq(:available)
        expect(own_host(other_service, writer.host).availability).to eq(:available)
      end

      it 'resets the backoff for both connections when one of them connects to the host' do
        service.set_availability(writer, :unavailable)
        clock_at(21)
        service.set_availability(writer, :unavailable)
        clock_at(22)
        other_service.set_availability(writer, :available)
        service.refresh_host_list
        expect(own_host(service, writer.host).availability).to eq(:available)

        # The next failure starts again at the base backoff period of 20 seconds, rather than the third
        # failure's 80 seconds.
        other_service.set_availability(writer, :unavailable)
        service.refresh_host_list
        clock_at(22 + 19)
        expect(own_host(service, writer.host).availability).to eq(:unavailable)
        clock_at(22 + 21)
        expect(own_host(service, writer.host).availability).to eq(:available)
      end
    end

    it 'keeps a separate backoff for a connection with different settings' do
      other_props = wrapper_props.merge(host_availability_strategy_initial_backoff_time_sec: 200.0)
      other_connection_service = instance_double('ConnectionService', wrapper_props: other_props)
      other_container = instance_double('ServiceContainer', storage_service: storage_service, dialect_service: dialect_service,
                                                            connection_service: other_connection_service,
                                                            event_publisher: event_publisher)
      other_service = described_class.new(other_container)
      other_service.host_list_provider = host_list_provider

      service.set_availability(writer, :unavailable)
      other_service.refresh_host_list

      other_writer = own_host(other_service, writer.host)
      expect(other_writer.availability_strategy).not_to be(own_host(service, writer.host).availability_strategy)
      # The other connection sees the mark and backs off with its own settings: 200 seconds.
      clock_at(199)
      expect(other_writer.availability).to eq(:unavailable)
      clock_at(201)
      expect(other_writer.availability).to eq(:available)
    end

    it 'leaves connections without the strategy unaffected' do
      plain_container = instance_double('ServiceContainer', storage_service: storage_service, dialect_service: dialect_service,
                                                            connection_service: instance_double('ConnectionService', wrapper_props: {}),
                                                            event_publisher: event_publisher)
      plain_service = described_class.new(plain_container)
      plain_service.host_list_provider = host_list_provider
      plain_service.refresh_host_list

      service.set_availability(writer, :unavailable)
      plain_writer = own_host(plain_service, writer.host)

      expect(plain_writer.availability_strategy).to be_instance_of(AwsAdvancedRubyDriverWrapper::Host::HostAvailabilityStrategy)
      expect(plain_writer.availability).to eq(:available)
    end

    context 'with max retries of 1' do
      let(:wrapper_props) { super().merge(host_availability_strategy_max_retries: 1) }

      it 'does not retry the host' do
        service.set_availability(writer, :unavailable)

        clock_at(100_000)
        expect(own_host(service, writer.host).availability).to eq(:unavailable)
      end

      it 'retries the host on the first refresh after the mark expires, 5 minutes after the last failure' do
        service.set_availability(writer, :unavailable)

        clock_at(299)
        service.refresh_host_list
        expect(own_host(service, writer.host).availability).to eq(:unavailable)

        clock_at(301)
        expect(own_host(service, writer.host).availability).to eq(:unavailable)
        service.refresh_host_list
        expect(own_host(service, writer.host).availability).to eq(:available)
      end
    end

    it 'keeps the mark of a host matched only by id, whose URL differs from the caller' do
      ip_writer = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: '10.0.0.1', port: '5432', id: 'writer-id')
      service.set_availability(ip_writer, :unavailable)

      service.refresh_host_list
      expect(own_host(service, writer.host).raw_availability).to eq(:unavailable)
    end
  end

  describe 'AwsAdvancedRubyDriverWrapper.clear_caches' do
    it 'forgets the host availability marks and strategies of the process' do
      described_class.availability_cache.put(writer.url, :unavailable)
      described_class.availability_strategies[[writer.url, {}]] = AwsAdvancedRubyDriverWrapper::Host::HostAvailabilityStrategy.new

      AwsAdvancedRubyDriverWrapper.clear_caches

      expect(described_class.availability_cache.get(writer.url)).to be_nil
      expect(described_class.availability_strategies).to be_empty
    end

    it 'forgets which host weight pairs have been checked' do
      logger = AwsAdvancedRubyDriverWrapper.logger
      allow(logger).to receive(:warn)
      warn = -> { AwsAdvancedRubyDriverWrapper::Host::HostWeightPairs.warn_unmatched('instance-9:2', [writer], :weight_pairs) }

      warn.call
      AwsAdvancedRubyDriverWrapper.clear_caches
      warn.call

      expect(logger).to have_received(:warn).twice
    ensure
      AwsAdvancedRubyDriverWrapper::Host::HostWeightPairs.clear_checked_values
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

    context 'when the provider replaces the hosts with equal ones' do
      let(:now) { [clock_start] }
      let(:fresh_writer) { writer.deep_dup.tap { |h| h.raw_availability = :available } }

      before do
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now.first }
        service.set_availability(writer, :unavailable)
        allow(host_list_provider).to receive(:refresh).and_return([fresh_writer])
      end

      it 'takes copies of the new hosts and restores a recent mark on them' do
        service.refresh_host_list

        expect(service.all_hosts.first).not_to be(fresh_writer)
        expect(service.all_hosts.first.availability).to eq(:unavailable)
        expect(fresh_writer.availability).to eq(:available)
      end

      it 'takes copies of the new hosts as they are once the mark has expired' do
        clock_at(301)
        service.refresh_host_list

        expect(service.all_hosts.first.availability).to eq(:available)
      end
    end

    it 'sees availability that the topology monitor sets on the provider hosts' do
      monitor_writer = writer.deep_dup.tap { |h| h.raw_availability = :unavailable }
      allow(host_list_provider).to receive(:refresh).and_return([monitor_writer])
      service.refresh_host_list

      expect(service.all_hosts.first.availability).to eq(:unavailable)
    end

    it 'shares marks with other connections on their next refresh, without writing to the provider hosts' do
      provider_hosts = [writer.deep_dup]
      allow(host_list_provider).to receive(:refresh).and_return(provider_hosts)
      other_service = described_class.new(service_container)
      other_service.host_list_provider = host_list_provider
      service.refresh_host_list
      other_service.refresh_host_list

      service.set_availability(writer, :unavailable)
      expect(other_service.all_hosts.first.availability).to eq(:available)

      other_service.refresh_host_list
      expect(other_service.all_hosts.first.availability).to eq(:unavailable)
      expect(provider_hosts.first.raw_availability).to eq(:available)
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

    it 'takes the new hosts when they equal the current ones' do
      fresh_writer = writer.deep_dup.tap { |h| h.weight = 42 }
      allow(host_list_provider).to receive(:force_refresh).with(false, 5.0).and_return([fresh_writer])
      service.force_refresh_host_list?
      expect(service.all_hosts.first.weight).to eq(42)
      expect(service.all_hosts.first).not_to be(fresh_writer)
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
        fastest_response_selector.record(reader.url, 2.0, ttl_sec: 60)
        fastest_response_selector.record(other_reader.url, 9.0, ttl_sec: 60)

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
