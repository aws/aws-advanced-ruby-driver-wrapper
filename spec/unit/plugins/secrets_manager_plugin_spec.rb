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
require 'aws-sdk-secretsmanager'
require 'aws_advanced_ruby_driver_wrapper/plugins/secrets_manager_plugin'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'
require 'aws_advanced_ruby_driver_wrapper/errors'

RSpec.describe AwsAdvancedRubyDriverWrapper::Plugins::SecretsManagerPlugin do
  let(:secret_json) { '{"username":"dbuser","password":"dbpass"}' }
  let(:secret_response) { double('GetSecretValueResponse', secret_string: secret_json) }
  let(:mock_sm_client) { instance_double(Aws::SecretsManager::Client) }
  let(:mock_credentials) { instance_double(Aws::Credentials, access_key_id: 'AKID', secret_access_key: 'SECRET') }
  let(:mock_storage_service) { instance_double(AwsAdvancedRubyDriverWrapper::Utils::Storage::StorageService) }
  let(:mock_driver_dialect) { double('DriverDialect', user_property_key: :user) }
  let(:mock_dialect_service) { double('DialectService', login_error?: false, driver_dialect: mock_driver_dialect) }
  let(:mock_service_container) do
    AwsAdvancedRubyDriverWrapper::Services::ServiceContainer.new(storage_service: mock_storage_service,
                                                                 dialect_service: mock_dialect_service)
  end

  let(:base_props) do
    props = Concurrent::Map.new
    props[:secret_id] = 'my-secret'
    props[:secret_region] = 'us-west-2'
    props
  end

  let(:host_info) do
    AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'db.example.com', port: '5432')
  end

  before do
    allow(Aws::CredentialProviderChain).to receive(:new).and_return(double(resolve: mock_credentials))
    allow(Aws::SecretsManager::Client).to receive(:new).and_return(mock_sm_client)
    allow(mock_sm_client).to receive(:get_secret_value).and_return(secret_response)
    allow(mock_storage_service).to receive(:register)
    allow(mock_storage_service).to receive(:get).and_return(nil)
    allow(mock_storage_service).to receive(:set)
    # Clear pending refreshes between tests
    described_class.pending_refreshes.each_pair { |k, _| described_class.pending_refreshes.delete(k) }
  end

  def build_plugin(props = base_props)
    described_class.new(mock_service_container, props)
  end

  describe '#initialize' do
    it 'registers the secrets cache partition with the disposal lifetime' do
      build_plugin
      expect(mock_storage_service).to have_received(:register).with(
        :secrets_manager, ttl: described_class::SECRET_CACHE_DISPOSAL_SEC
      )
    end

    it 'raises when secret_id is missing' do
      base_props.delete(:secret_id)
      expect { build_plugin }.to raise_error(
        AwsAdvancedRubyDriverWrapper::Errors::SecretsManagerAuthError, /secret_id is required/
      )
    end

    it 'raises when region cannot be determined' do
      base_props.delete(:secret_region)
      expect { build_plugin }.to raise_error(
        AwsAdvancedRubyDriverWrapper::Errors::SecretsManagerAuthError, /Unable to determine region/
      )
    end

    # Drives through #connect and asserts the resolved region via the cache key, which starts
    # "<secret_id>:<region>:" - the observable signal that ARN parsing worked.
    def expect_region_parsed_from_arn(arn, expected_region)
      props = Concurrent::Map.new
      props[:secret_id] = arn
      plugin = build_plugin(props)
      plugin.connect(host_info, Concurrent::Map.new, true, -> {})
      expect(mock_storage_service).to have_received(:get).with(
        described_class::SECRETS_MANAGER_CACHE_NAME, a_collection_starting_with(arn, expected_region)
      )
    end

    it 'parses region from ARN when no explicit region' do
      expect_region_parsed_from_arn('arn:aws:secretsmanager:eu-west-1:123456789:secret:my-secret', 'eu-west-1')
    end

    it 'parses region from an aws-cn (China) ARN' do
      expect_region_parsed_from_arn('arn:aws-cn:secretsmanager:cn-north-1:123456789:secret:my-secret', 'cn-north-1')
    end

    it 'parses region from an aws-us-gov (GovCloud) ARN' do
      expect_region_parsed_from_arn('arn:aws-us-gov:secretsmanager:us-gov-west-1:123456789:secret:my-secret', 'us-gov-west-1')
    end

    it 'clamps expiration below minimum to 300' do
      base_props[:secret_expiration_sec] = 100
      allow(AwsAdvancedRubyDriverWrapper.logger).to receive(:warn)
      build_plugin
      expect(AwsAdvancedRubyDriverWrapper.logger).to have_received(:warn)
        .with(/expiration 100\.0s below minimum #{described_class::MIN_EXPIRATION_SEC}s, clamping/o)
    end

    it 'clamps expiration above the maximum, reserving the SWR revalidation window' do
      base_props[:secret_expiration_sec] = described_class::SECRET_CACHE_DISPOSAL_SEC
      allow(AwsAdvancedRubyDriverWrapper.logger).to receive(:warn)
      build_plugin
      expect(AwsAdvancedRubyDriverWrapper.logger).to have_received(:warn)
        .with(/exceeds the #{described_class::MAX_EXPIRATION_SEC}s maximum/o)
    end
  end

  describe '#connect' do
    it 'fetches secret and injects username/password into props' do
      plugin = build_plugin
      props = Concurrent::Map.new
      result = nil

      plugin.connect(host_info, props, true, -> { result = [props[:user], props[:password]] })

      expect(result).to eq(%w[dbuser dbpass])
    end

    it 'uses cached entry when fresh' do
      cached = described_class::SecretEntry.new(
        username: 'cached_user', password: 'cached_pass',
        expires_at: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 900
      )
      allow(mock_storage_service).to receive(:get).and_return(cached)

      plugin = build_plugin
      props = Concurrent::Map.new
      result = nil

      plugin.connect(host_info, props, true, -> { result = [props[:user], props[:password]] })

      expect(result).to eq(%w[cached_user cached_pass])
      expect(mock_sm_client).not_to have_received(:get_secret_value)
    end
  end

  describe 'login error retry' do
    it 'retries with fresh credentials on login error' do
      cached = described_class::SecretEntry.new(
        username: 'old_user', password: 'old_pass',
        expires_at: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 900
      )
      allow(mock_storage_service).to receive(:get).and_return(cached)
      allow(mock_dialect_service).to receive(:login_error?).and_return(true)

      plugin = build_plugin
      props = Concurrent::Map.new
      call_count = 0

      callable = lambda do
        call_count += 1
        raise StandardError, 'Access denied' if call_count == 1
      end

      plugin.connect(host_info, props, true, callable)

      expect(call_count).to eq(2)
      expect(props[:user]).to eq('dbuser')
      expect(props[:password]).to eq('dbpass')
    end

    it 'raises when retry also fails' do
      cached = described_class::SecretEntry.new(
        username: 'old_user', password: 'old_pass',
        expires_at: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 900
      )
      allow(mock_storage_service).to receive(:get).and_return(cached)
      allow(mock_dialect_service).to receive(:login_error?).and_return(true)

      plugin = build_plugin
      props = Concurrent::Map.new

      callable = -> { raise StandardError, 'Access denied' }

      expect do
        plugin.connect(host_info, props, true, callable)
      end.to raise_error(StandardError, 'Access denied')
    end

    it 'does not retry when secret was freshly fetched' do
      allow(mock_dialect_service).to receive(:login_error?).and_return(true)

      plugin = build_plugin
      props = Concurrent::Map.new

      expect do
        plugin.connect(host_info, props, true, -> { raise StandardError, 'Access denied' })
      end.to raise_error(StandardError, 'Access denied')

      # Only one fetch call since it was fresh, no retry
      expect(mock_sm_client).to have_received(:get_secret_value).once
    end
  end

  describe 'custom JSON keys' do
    it 'uses custom username and password keys' do
      base_props[:secret_username_key] = 'db_user'
      base_props[:secret_password_key] = 'db_pass'

      custom_json = '{"db_user":"custom_user","db_pass":"custom_pass"}'
      allow(mock_sm_client).to receive(:get_secret_value)
        .and_return(double('Response', secret_string: custom_json))

      plugin = build_plugin
      props = Concurrent::Map.new
      result = nil

      plugin.connect(host_info, props, true, -> { result = [props[:user], props[:password]] })

      expect(result).to eq(%w[custom_user custom_pass])
    end

    it 'raises when JSON is missing required keys' do
      allow(mock_sm_client).to receive(:get_secret_value)
        .and_return(double('Response', secret_string: '{"other":"value"}'))

      plugin = build_plugin
      props = Concurrent::Map.new

      expect do
        plugin.connect(host_info, props, true, -> {})
      end.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::SecretsManagerAuthError, /missing required keys/)
    end

    it 'does not leak the plaintext secret when the secret is not valid JSON' do
      plaintext_secret = 'super-secret-plaintext-password-123'
      allow(mock_sm_client).to receive(:get_secret_value)
        .and_return(double('Response', secret_string: plaintext_secret))

      plugin = build_plugin
      props = Concurrent::Map.new

      error = nil
      begin
        plugin.connect(host_info, props, true, -> {})
      rescue AwsAdvancedRubyDriverWrapper::Errors::SecretsManagerAuthError => e
        error = e
      end

      expect(error).not_to be_nil
      expect(error.message).not_to include(plaintext_secret)
      expect(error.message).to match(/not in the expected JSON format/)
    end
  end

  describe 'custom endpoint' do
    it 'passes endpoint to the client' do
      base_props[:secret_endpoint] = 'http://localhost:4566'
      plugin = build_plugin
      props = Concurrent::Map.new
      plugin.connect(host_info, props, true, -> {})
      expect(Aws::SecretsManager::Client).to have_received(:new).with(
        hash_including(endpoint: 'http://localhost:4566')
      )
    end
  end

  describe '.clear_cache' do
    it 'clears the secrets_manager cache partition' do
      allow(mock_storage_service).to receive(:clear)
      described_class.clear_cache(mock_storage_service)
      expect(mock_storage_service).to have_received(:clear).with(:secrets_manager)
    end
  end

  describe '#internal_connect' do
    it 'behaves the same as connect' do
      plugin = build_plugin
      props = Concurrent::Map.new
      result = nil

      plugin.internal_connect(host_info, props, nil, true, -> { result = [props[:user], props[:password]] })

      expect(result).to eq(%w[dbuser dbpass])
    end
  end

  # The cached secret and the in-flight fetch are keyed by everything the fetched value depends on:
  # the secret, its region and endpoint, the AWS credentials it is read with, and the JSON keys the
  # username and password are picked with.
  describe 'cache key' do
    def plugin_with(credentials: mock_credentials, endpoint: nil, username_key: nil, password_key: nil)
      props = Concurrent::Map.new
      props[:secret_id] = 'my-secret'
      props[:secret_region] = 'us-west-2'
      props[:aws_credentials_provider] = credentials
      props[:secret_endpoint] = endpoint if endpoint
      props[:secret_username_key] = username_key if username_key
      props[:secret_password_key] = password_key if password_key
      build_plugin(props)
    end

    def keys_read_by(plugin)
      keys = []
      allow(mock_storage_service).to receive(:get) do |_name, key|
        keys << key
        nil
      end
      plugin.connect(host_info, Concurrent::Map.new, true, -> {})
      keys
    end

    it 'holds the secret id, region, endpoint, JSON keys, and credentials identity' do
      expect(described_class.cache_key('my-secret', 'us-west-2', 'http://localhost:4566', 'user', 'pass', 'abc123'))
        .to eq(['my-secret', 'us-west-2', 'http://localhost:4566', 'user', 'pass', 'abc123'])
      expect(described_class.cache_key('my-secret', 'us-west-2', nil, 'user', 'pass', 'abc123'))
        .to eq(['my-secret', 'us-west-2', nil, 'user', 'pass', 'abc123'])
    end

    it 'keeps keys apart when a value contains a colon' do
      first = described_class.cache_key('my-secret', 'us-west-2', nil, 'a:b', 'c', 'abc123')
      second = described_class.cache_key('my-secret', 'us-west-2', nil, 'a', 'b:c', 'abc123')

      expect(first).not_to eq(second)
    end

    it 'is not changed by a later mutation of a value it was built from' do
      username_key = +'app_username'
      key = described_class.cache_key('my-secret', 'us-west-2', nil, username_key, 'app_password', 'abc123')

      username_key << '_changed'

      expect(key).to eq(['my-secret', 'us-west-2', nil, 'app_username', 'app_password', 'abc123'])
      expect(key.compact).to all(be_frozen)
    end

    context 'when the secret holds more than one user' do
      let(:secret_json) do
        '{"username":"dbuser","password":"dbpass","app_username":"app","app_password":"app_pass",' \
          '"migration_username":"migrator","migration_password":"m_pass"}'
      end

      it 'gives connections with different username JSON keys different keys' do
        first = keys_read_by(plugin_with(username_key: 'app_username'))
        second = keys_read_by(plugin_with(username_key: 'migration_username'))

        expect(first.uniq).not_to eq(second.uniq)
      end

      it 'gives connections with different password JSON keys different keys' do
        first = keys_read_by(plugin_with(password_key: 'app_password'))
        second = keys_read_by(plugin_with(password_key: 'migration_password'))

        expect(first.uniq).not_to eq(second.uniq)
      end

      it 'gives connections with the same non-default JSON keys the same key' do
        first = keys_read_by(plugin_with(username_key: +'app_username', password_key: +'app_password'))
        second = keys_read_by(plugin_with(username_key: +'app_username', password_key: +'app_password'))

        expect(first.uniq).to eq(second.uniq)
      end

      # A connection that joined another's in-flight fetch would be handed the user picked with the
      # other connection's JSON keys, so each set of keys starts its own fetch. Each fetch waits until
      # both have started, so the two are always in flight together: a connection that joined the
      # other's fetch instead would leave only one call, which waits out the timeout.
      it 'does not share an in-flight fetch between connections with different JSON keys' do
        call_count = Concurrent::AtomicFixnum.new(0)
        both_started = Concurrent::CountDownLatch.new(2)
        allow(mock_sm_client).to receive(:get_secret_value) do
          call_count.increment
          both_started.count_down
          both_started.wait(1)
          secret_response
        end

        plugins = [plugin_with(username_key: 'app_username', password_key: 'app_password'),
                   plugin_with(username_key: 'migration_username', password_key: 'migration_password')]
        results = Array.new(plugins.size)
        threads = plugins.each_with_index.map do |plugin, i|
          Thread.new do
            props = Concurrent::Map.new
            plugin.connect(host_info, props, true, -> {})
            results[i] = props[:user]
          end
        end
        threads.each(&:join)

        expect(call_count.value).to eq(2)
        expect(results).to eq(%w[app migrator])
      end
    end

    # One secret holding two database users under different JSON keys: each connection must log in
    # as the user its own keys pick, even though both read the same secret through a shared cache.
    it 'gives each set of JSON keys its own user from a shared secret' do
      real_storage = AwsAdvancedRubyDriverWrapper::Utils::Storage::StorageService.new(event_publisher: nil)
      allow(mock_service_container).to receive(:storage_service).and_return(real_storage)
      allow(mock_sm_client).to receive(:get_secret_value).and_return(
        double('GetSecretValueResponse', secret_string: '{"app_username":"app","app_password":"app_pass",' \
                                                        '"migration_username":"migrator","migration_password":"m_pass"}')
      )
      app = plugin_with(username_key: 'app_username', password_key: 'app_password')
      migration = plugin_with(username_key: 'migration_username', password_key: 'migration_password')

      app_props = Concurrent::Map.new
      migration_props = Concurrent::Map.new
      app.connect(host_info, app_props, true, -> {})
      migration.connect(host_info, migration_props, true, -> {})

      expect([app_props[:user], app_props[:password]]).to eq(%w[app app_pass])
      expect([migration_props[:user], migration_props[:password]]).to eq(%w[migrator m_pass])
    ensure
      real_storage&.shutdown
    end

    it 'gives connections with different AWS credentials different keys' do
      first = keys_read_by(plugin_with(credentials: Aws::Credentials.new('AKID1', 'SECRET1')))
      second = keys_read_by(plugin_with(credentials: Aws::Credentials.new('AKID2', 'SECRET2')))

      expect(first.uniq).not_to eq(second.uniq)
    end

    it 'gives connections with the same AWS credentials the same key' do
      first = keys_read_by(plugin_with(credentials: Aws::Credentials.new('AKID1', 'SECRET1')))
      second = keys_read_by(plugin_with(credentials: Aws::Credentials.new('AKID1', 'SECRET1')))

      expect(first.uniq).to eq(second.uniq)
    end

    it 'gives connections to different endpoints different keys' do
      first = keys_read_by(plugin_with(endpoint: 'https://secretsmanager.us-west-2.amazonaws.com'))
      second = keys_read_by(plugin_with(endpoint: 'http://localhost:4566'))

      expect(first.uniq).not_to eq(second.uniq)
    end

    # The secret does not depend on which database host a connection goes to, so connections to the
    # writer, a reader, or an instance endpoint all share one cached secret.
    it 'gives connections to different database hosts the same key' do
      plugin = plugin_with(endpoint: 'http://localhost:4566')
      keys = []
      allow(mock_storage_service).to receive(:get) do |_name, key|
        keys << key
        nil
      end
      hosts = %w[mydb.cluster-xyz.us-west-2.rds.amazonaws.com mydb.cluster-ro-xyz.us-west-2.rds.amazonaws.com
                 mydb-instance-1.xyz.us-west-2.rds.amazonaws.com]

      hosts.each do |host|
        host_info = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: host, port: '5432')
        plugin.connect(host_info, Concurrent::Map.new, true, -> {})
      end

      expect(keys.uniq.size).to eq(1)
    end

    it 'never puts the access key id itself in the key' do
      keys = keys_read_by(plugin_with(credentials: Aws::Credentials.new('AKIDVISIBLE', 'SECRET')))

      expect(keys).to all(satisfy { |key| key.none? { |part| part.to_s.include?('AKIDVISIBLE') } })
    end

    it 'stores the fetched secret under the key it was read with' do
      read_keys = []
      stored_keys = []
      allow(mock_storage_service).to receive(:get) do |_name, key|
        read_keys << key
        nil
      end
      allow(mock_storage_service).to receive(:set) { |_name, key, _value| stored_keys << key }

      plugin_with.connect(host_info, Concurrent::Map.new, true, -> {})

      expect(stored_keys).to eq(read_keys.uniq)
    end

    # With no credentials there is nothing to tell one connection's secret from another's.
    it 'neither reads nor writes the cache when the provider resolves to no credentials' do
      props = Concurrent::Map.new
      plugin_with(credentials: double('EmptyProvider', credentials: nil)).connect(host_info, props, true, -> {})

      expect(props[:user]).to eq('dbuser')
      expect(mock_storage_service).not_to have_received(:get)
      expect(mock_storage_service).not_to have_received(:set)
      expect(described_class.pending_refreshes).to be_empty
    end

    # The SDK resolves credentials again when it sends the request, so a fetch can succeed even
    # though the provider had none when the key was built. That secret must not be cached.
    it 'does not cache a secret fetched after the provider had no credentials when the key was built' do
      provider = double('LateProvider')
      allow(provider).to receive(:credentials).and_return(nil, Aws::Credentials.new('AKID1', 'SECRET1'))

      plugin_with(credentials: provider).connect(host_info, Concurrent::Map.new, true, -> {})

      expect(mock_sm_client).to have_received(:get_secret_value)
      expect(mock_storage_service).not_to have_received(:set)
    end

    # The provider is read once per fetch, and that one snapshot both builds the key and signs the
    # request, so a refresh in between cannot put a secret read with one key under another's.
    it 'fetches with the same credentials the key was built from' do
      provider = double('RefreshingProvider')
      allow(provider).to receive(:credentials).and_return(Aws::Credentials.new('AKID1', 'SECRET1'),
                                                          Aws::Credentials.new('AKID2', 'SECRET2'))
      client_key_ids = []
      allow(Aws::SecretsManager::Client).to receive(:new) do |**opts|
        client_key_ids << opts[:credentials].access_key_id
        mock_sm_client
      end
      stored_keys = []
      allow(mock_storage_service).to receive(:set) { |_name, key, _value| stored_keys << key }

      plugin_with(credentials: provider).connect(host_info, Concurrent::Map.new, true, -> {})

      identity = AwsAdvancedRubyDriverWrapper::Utils::AwsCredentialsUtils.identity(Aws::Credentials.new('AKID1', 'x'))
      expect(client_key_ids).to eq(['AKID1'])
      expect(stored_keys).to eq([['my-secret', 'us-west-2', nil, 'username', 'password', identity]])
    end

    it 'does not share an in-flight fetch between connections with different AWS credentials' do
      call_count = Concurrent::AtomicFixnum.new(0)
      allow(mock_sm_client).to receive(:get_secret_value) do
        call_count.increment
        sleep(0.05)
        secret_response
      end

      plugins = [plugin_with(credentials: Aws::Credentials.new('AKID1', 'SECRET1')),
                 plugin_with(credentials: Aws::Credentials.new('AKID2', 'SECRET2'))]
      threads = plugins.map do |plugin|
        Thread.new { plugin.connect(host_info, Concurrent::Map.new, true, -> {}) }
      end
      threads.each(&:join)

      expect(call_count.value).to eq(2)
    end
  end

  describe 'fetch timeout' do
    it 'raises an auth error instead of returning no secret when the fetch does not finish in time' do
      stub_const("#{described_class}::SYNC_FETCH_TIMEOUT_SEC", 0.05)
      allow(mock_sm_client).to receive(:get_secret_value) do
        sleep(0.5)
        secret_response
      end

      expect { build_plugin.connect(host_info, Concurrent::Map.new, true, -> {}) }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::SecretsManagerAuthError, /Timed out fetching secret/)
    end
  end

  describe '.release_pending_refreshes_after_fork' do
    it 'forgets in-flight fetches so a later fetch for the same key starts a new one' do
      stuck = Concurrent::Promises.resolvable_future
      described_class.pending_refreshes['some-key'] = stuck

      described_class.release_pending_refreshes_after_fork

      expect(described_class.pending_refreshes).to be_empty
    end
  end

  describe 'thundering herd protection' do
    it 'deduplicates concurrent fetches for the same key' do
      call_count = Concurrent::AtomicFixnum.new(0)
      allow(mock_sm_client).to receive(:get_secret_value) do
        call_count.increment
        sleep(0.05)
        secret_response
      end

      plugin = build_plugin
      threads = Array.new(3) do
        Thread.new do
          p = Concurrent::Map.new
          plugin.connect(host_info, p, true, -> {})
        end
      end
      threads.each(&:join)

      # Should have only one actual API call due to dedup
      expect(call_count.value).to eq(1)
    end
  end

  describe 'rotation retry budget' do
    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    let(:rotation_props) do
      props = Concurrent::Map.new
      props[:secret_id] = 'my-secret'
      props[:secret_region] = 'us-west-2'
      props[:secret_rotation_retry_timeout_sec] = 5.0
      props[:secret_rotation_retry_base_delay_sec] = 0.05
      props
    end

    it 'uses the cached secret on the first attempt without fetching' do
      cached = described_class::SecretEntry.new(
        username: 'cached_user', password: 'cached_pass', expires_at: now + 900
      )
      allow(mock_storage_service).to receive(:get).and_return(cached)

      plugin = build_plugin(rotation_props)
      props = Concurrent::Map.new
      plugin.connect(host_info, props, true, -> {})

      expect(props[:user]).to eq('cached_user')
      expect(mock_sm_client).not_to have_received(:get_secret_value)
    end

    it 'does not enter the retry budget when the timeout is 0 (disabled)' do
      cached = described_class::SecretEntry.new(
        username: 'old_user', password: 'old_pass', expires_at: now + 900
      )
      allow(mock_storage_service).to receive(:get).and_return(cached)
      allow(mock_dialect_service).to receive(:login_error?).and_return(true)

      plugin = build_plugin # default: rotation_retry_timeout_sec = 0
      props = Concurrent::Map.new
      call_count = 0

      callable = lambda do
        call_count += 1
        raise StandardError, 'Access denied'
      end

      expect do
        plugin.connect(host_info, props, true, callable)
      end.to raise_error(StandardError, 'Access denied')

      # Only 2 attempts: cached attempt + one forced refetch retry, then it gives up.
      expect(call_count).to eq(2)
    end

    it 'keeps re-fetching a cold cache until credentials are promoted' do
      allow(mock_storage_service).to receive(:get).and_return(nil)
      allow(mock_dialect_service).to receive(:login_error?).and_return(true)

      call_count = 0
      callable = lambda do
        call_count += 1
        raise StandardError, 'Access denied' if call_count < 3
      end

      plugin = build_plugin(rotation_props)
      expect { plugin.connect(host_info, Concurrent::Map.new, true, callable) }.not_to raise_error
      expect(call_count).to eq(3)
      expect(mock_sm_client).to have_received(:get_secret_value).at_least(2).times
    end

    it 'reports the login error when the budget is exhausted, not a transient fetch error' do
      cached = described_class::SecretEntry.new(
        username: 'old_user', password: 'old_pass', expires_at: now + 900
      )
      allow(mock_storage_service).to receive(:get).and_return(cached)
      allow(mock_dialect_service).to receive(:login_error?).and_return(true)

      seq = 0
      allow(mock_sm_client).to receive(:get_secret_value) do
        seq += 1
        raise StandardError, 'Throttling: Rate exceeded' if seq == 2

        secret_response
      end

      short_budget = rotation_props.tap { |p| p[:secret_rotation_retry_timeout_sec] = 0.4 }
      plugin = build_plugin(short_budget)

      error = nil
      begin
        plugin.connect(host_info, Concurrent::Map.new, true, -> { raise StandardError, 'Access denied' })
      rescue StandardError => e
        error = e
      end

      expect(error.message).to eq('Access denied')
      expect(seq).to be >= 3
    end

    it 'raises a non-login error immediately without re-fetching' do
      allow(mock_storage_service).to receive(:get).and_return(nil)
      allow(mock_dialect_service).to receive(:login_error?).and_return(false)

      plugin = build_plugin(rotation_props)
      call_count = 0
      callable = lambda do
        call_count += 1
        raise StandardError, 'network error'
      end

      expect do
        plugin.connect(host_info, Concurrent::Map.new, true, callable)
      end.to raise_error(StandardError, 'network error')

      expect(call_count).to eq(1)
      expect(mock_sm_client).to have_received(:get_secret_value).once
    end

    it 'caps the backoff delay and stays within the configured timeout' do
      allow(mock_storage_service).to receive(:get).and_return(nil)
      allow(mock_dialect_service).to receive(:login_error?).and_return(true)

      budget_sec = 1.0
      props = rotation_props.tap do |p|
        p[:secret_rotation_retry_timeout_sec] = budget_sec
        p[:secret_rotation_retry_base_delay_sec] = 0.1
      end
      plugin = build_plugin(props)

      slept = []
      original_sleep = Kernel.method(:sleep)
      allow(plugin).to receive(:sleep) do |sec|
        slept << sec
        original_sleep.call(sec)
      end

      start = now
      expect do
        plugin.connect(host_info, Concurrent::Map.new, true, -> { raise StandardError, 'Access denied' })
      end.to raise_error(StandardError, 'Access denied')
      elapsed = now - start

      expect(slept).not_to be_empty
      expect(slept.max).to be <= described_class::MAX_RETRY_DELAY_SEC
      expect(slept.first).to be <= slept.last
      expect(elapsed).to be < budget_sec + 0.5
    end

    it 'serves a stale entry and refreshes in the background through the real storage layer' do
      real_storage = AwsAdvancedRubyDriverWrapper::Utils::Storage::StorageService.new(event_publisher: nil)
      allow(mock_service_container).to receive(:storage_service).and_return(real_storage)

      plugin = build_plugin(base_props)

      stale = described_class::SecretEntry.new(
        username: 'stale_user', password: 'stale_pass', expires_at: now - 1
      )
      credentials = AwsAdvancedRubyDriverWrapper::Utils::AwsCredentialsUtils.snapshot(mock_credentials)
      real_storage.set(described_class::SECRETS_MANAGER_CACHE_NAME, plugin.send(:secret_cache_key, credentials), stale)

      props = Concurrent::Map.new
      plugin.connect(host_info, props, true, -> {})

      expect(props[:user]).to eq('stale_user')
      sleep(0.1)
      expect(mock_sm_client).to have_received(:get_secret_value)
    ensure
      real_storage&.shutdown
    end
  end

  describe 'SecretEntry redaction' do
    let(:entry) do
      described_class::SecretEntry.new(username: 'dbuser', password: 'super-secret-pass', expires_at: 123.0)
    end

    it 'redacts the password in #inspect while keeping the username' do
      expect(entry.inspect).not_to include('super-secret-pass')
      expect(entry.inspect).to include(AwsAdvancedRubyDriverWrapper::REDACTED)
      expect(entry.inspect).to include('dbuser')
    end

    it 'redacts the password in #to_s' do
      expect(entry.to_s).not_to include('super-secret-pass')
      expect(entry.to_s).to include(AwsAdvancedRubyDriverWrapper::REDACTED)
    end

    it 'redacts the password when interpolated into a string' do
      expect("entry=#{entry}").not_to include('super-secret-pass')
    end

    it 'still exposes the password via the accessor for internal use' do
      expect(entry.password).to eq('super-secret-pass')
    end
  end

  describe 'telemetry' do
    include TelemetryHelper

    let(:mock_service_container) do
      AwsAdvancedRubyDriverWrapper::Services::ServiceContainer.new(
        storage_service: mock_storage_service, dialect_service: mock_dialect_service,
        telemetry_factory: AwsAdvancedRubyDriverWrapper::Utils::Telemetry::TelemetryFactory.new(telemetry_props)
      )
    end

    it 'counts each credentials lookup and records it as a span' do
      fetched = counter_value('secrets_manager.fetch_credentials.count')

      in_application_span { build_plugin.connect(host_info, {}, true, -> { :connection }) }

      expect(counter_value('secrets_manager.fetch_credentials.count')).to eq(fetched + 1)
      span = span_named('fetch credentials')
      expect(span.parent_span_id).to eq(span_named('application').span_id)
      expect(span.status.code).to eq(OpenTelemetry::Trace::Status::UNSET)
    end

    it 'counts the re-fetch after a login error with cached credentials as a second lookup' do
      cached = described_class::SecretEntry.new(username: 'old', password: 'old',
                                                expires_at: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 600)
      allow(mock_storage_service).to receive(:get).and_return(cached)
      allow(mock_dialect_service).to receive(:login_error?).and_return(true)
      attempts = 0
      fetched = counter_value('secrets_manager.fetch_credentials.count')

      build_plugin.connect(host_info, {}, true, lambda {
        attempts += 1
        raise StandardError, 'login failed' if attempts == 1

        :connection
      })

      expect(counter_value('secrets_manager.fetch_credentials.count')).to eq(fetched + 2)
    end

    it 'records a failed lookup as a failed span' do
      allow(mock_sm_client).to receive(:get_secret_value).and_raise(StandardError, 'access denied')

      in_application_span do
        expect { build_plugin.connect(host_info, {}, true, -> { :connection }) }.to raise_error(StandardError)
      end

      expect(span_named('fetch credentials').status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
    end
  end
end
