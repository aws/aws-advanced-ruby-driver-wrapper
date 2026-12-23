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

require_relative 'wrapper_property'
require_relative 'host/exponential_backoff_host_availability_strategy'
require_relative 'host/host_weight_pairs'

module AwsAdvancedRubyDriverWrapper
  module PropertyDefinition
    POSITIVE_INTEGER = lambda do |val, name|
      raise ArgumentError, "#{name} must be a positive integer, got: #{val.inspect}" unless val&.to_i&.positive?
    end

    NON_NEGATIVE_INTEGER = lambda do |val, name|
      raise ArgumentError, "#{name} must be a non-negative integer, got: #{val.inspect}" if val&.to_i&.negative?
    end

    POSITIVE_FLOAT = lambda do |val, name|
      raise ArgumentError, "#{name} must be a positive number, got: #{val.inspect}" unless val&.to_f&.positive?
    end

    NON_NEGATIVE_FLOAT = lambda do |val, name|
      raise ArgumentError, "#{name} must be a non-negative number, got: #{val.inspect}" if val&.to_f&.negative?
    end

    # Upper bound for the IAM token cache TTL. An RDS IAM auth token is only valid for 15 minutes
    # (900s), so the cache must expire strictly before then to guarantee a cached token is never
    # reused past its lifetime.
    IAM_MAX_EXPIRATION_SEC = 870.0

    IAM_EXPIRATION_SEC_BOUND = lambda do |val, name|
      f = val&.to_f
      unless f&.positive? && f <= IAM_MAX_EXPIRATION_SEC
        raise ArgumentError,
              "#{name} must be greater than 0 and at most #{IAM_MAX_EXPIRATION_SEC} seconds " \
              "(the maximum keeps the IAM token cache below its 15-minute validity), got: #{val.inspect}"
      end
    end

    PG_QUERY_TIMEOUT_MAX_SEC = 900.0

    PG_QUERY_TIMEOUT_SEC_VALIDATOR = lambda do |val, name|
      next if val.nil?

      number = Float(val, exception: false)
      unless number&.finite? && number >= 0 && number <= PG_QUERY_TIMEOUT_MAX_SEC
        raise ArgumentError, "#{name} must be a number from 0 to #{PG_QUERY_TIMEOUT_MAX_SEC.to_i} seconds, got: #{val.inspect}"
      end
    end

    # -- General --
    CLUSTER_ID = WrapperProperty.new(:cluster_id, 'Unique identifier for the database cluster', default_value: '1', type: String)
    PLUGINS = WrapperProperty.new(:wrapper_plugins, 'Comma-separated list of plugin codes', default_value: 'failover,initial_connection',
                                                                                            type: String)
    DIALECT = WrapperProperty.new(:wrapper_dialect, 'The database dialect identifier for the database in use.', type: String)
    AWS_CREDENTIALS_PROVIDER = WrapperProperty.new(:aws_credentials_provider,
                                                   'AWS credentials provider for the plugins that call AWS services',
                                                   default_value: nil)
    # -- Telemetry --
    ENABLE_TELEMETRY = WrapperProperty.new(
      :enable_telemetry,
      'Enables telemetry and observability of the wrapper.',
      default_value: false,
      type: :boolean
    )
    TELEMETRY_SUBMIT_TOP_LEVEL = WrapperProperty.new(
      :telemetry_submit_top_level,
      'Submit the traces of wrapper calls as top-level traces, rather than only as children of a trace already in progress.',
      default_value: false,
      type: :boolean
    )
    TELEMETRY_TRACES_BACKEND = WrapperProperty.new(
      :telemetry_traces_backend,
      'Method to export the telemetry traces of the wrapper. Valid values are otlp and none.',
      default_value: nil,
      type: String
    )
    TELEMETRY_METRICS_BACKEND = WrapperProperty.new(
      :telemetry_metrics_backend,
      'Method to export the telemetry metrics of the wrapper. Valid values are otlp and none.',
      default_value: nil,
      type: String
    )
    TELEMETRY_FAILOVER_ADDITIONAL_TOP_TRACE = WrapperProperty.new(
      :telemetry_failover_additional_top_trace,
      'Also submit the trace of each failover as a top-level trace of its own. Only a failover that was ' \
      'traced is submitted: one inside a trace in progress, or inside a wrapper call that was submitted ' \
      'as a top-level trace.',
      default_value: false,
      type: :boolean
    )
    # -- Host Availability --
    DEFAULT_HOST_AVAILABILITY_STRATEGY = WrapperProperty.new(
      :default_host_availability_strategy,
      "How the wrapper treats a host after it is marked unavailable. Set to 'exponential_backoff' to let an " \
      'unavailable host be retried after a backoff period that doubles each time a retry fails. Either way, a ' \
      'connection treats the host as available again on its first host list refresh at least 5 minutes after the ' \
      'host was last marked unavailable. When not set, the host is skipped until then, or until it is marked ' \
      'available again.',
      default_value: nil,
      type: String,
      validator: lambda do |val, name|
        next if val.to_s.strip.empty?
        next if val.to_s.strip.casecmp?(Host::ExponentialBackoffHostAvailabilityStrategy::NAME)

        raise ArgumentError,
              "#{name} must be '#{Host::ExponentialBackoffHostAvailabilityStrategy::NAME}' or not set, got: #{val.inspect}"
      end
    )
    HOST_AVAILABILITY_STRATEGY_MAX_RETRIES = WrapperProperty.new(
      :host_availability_strategy_max_retries,
      'For the exponential_backoff host availability strategy, the number of failures in a row before a host is ' \
      'no longer retried after a backoff period. Failures reported while the host is backing off count as one. It ' \
      'is then retried on the first host list refresh at least 5 minutes after its last failure.',
      default_value: Host::ExponentialBackoffHostAvailabilityStrategy::DEFAULT_MAX_RETRIES,
      type: Integer,
      validator: POSITIVE_INTEGER
    )
    HOST_AVAILABILITY_STRATEGY_INITIAL_BACKOFF_TIME_SEC = WrapperProperty.new(
      :host_availability_strategy_initial_backoff_time_sec,
      'For the exponential_backoff host availability strategy, the first backoff period in seconds. It doubles ' \
      'with each further failure in a row: the period lasts this long times 2 to the power of one less than the ' \
      'number of failures in a row. A longer period ends at the first host list refresh at least 5 minutes after ' \
      'the last failure.',
      default_value: Host::ExponentialBackoffHostAvailabilityStrategy::DEFAULT_INITIAL_BACKOFF_TIME_SEC,
      type: Float,
      validator: POSITIVE_FLOAT
    )
    # -- Host Selection --
    ROUND_ROBIN_HOST_WEIGHT_PAIRS = WrapperProperty.new(
      :round_robin_host_weight_pairs,
      'Comma-separated list of <host>:<weight> pairs for the round_robin host selection strategy, keyed by instance ID ' \
      'or host name. The weight is the number of times in a row the host is selected in each cycle, and must be an ' \
      'integer of 1 or more.',
      default_value: nil,
      type: String,
      validator: ->(val, name) { Host::HostWeightPairs.parse(val, name) }
    )
    ROUND_ROBIN_DEFAULT_WEIGHT = WrapperProperty.new(
      :round_robin_default_weight,
      'The round_robin weight of any host not named in round_robin_host_weight_pairs. Must be an integer of 1 or more.',
      default_value: 1,
      type: Integer,
      validator: ->(val, name) { Host::HostWeightPairs.parse_weight(val, name) }
    )
    WEIGHTED_RANDOM_HOST_WEIGHT_PAIRS = WrapperProperty.new(
      :weighted_random_host_weight_pairs,
      'Comma-separated list of <host>:<weight> pairs for the weighted_random host selection strategy, keyed by instance ID ' \
      'or host name. A host is selected with a probability proportional to its weight, which must be an integer of 1 or ' \
      'more. Hosts not named get weighted_random_default_weight.',
      default_value: nil,
      type: String,
      validator: ->(val, name) { Host::HostWeightPairs.parse(val, name) }
    )
    WEIGHTED_RANDOM_DEFAULT_WEIGHT = WrapperProperty.new(
      :weighted_random_default_weight,
      'The weighted_random weight of any host not named in weighted_random_host_weight_pairs. Must be an integer of 1 or more.',
      default_value: 1,
      type: Integer,
      validator: ->(val, name) { Host::HostWeightPairs.parse_weight(val, name) }
    )
    # -- Fastest Response --
    FASTEST_RESPONSE_MEASUREMENT_INTERVAL_SEC = WrapperProperty.new(
      :fastest_response_measurement_interval_sec,
      'Interval in seconds between measurements of the response time of each database host, used by the ' \
      'fastest_response plugin and host selection strategy.',
      default_value: 30.0, type: Float, validator: POSITIVE_FLOAT
    )
    FASTEST_RESPONSE_MEASUREMENT_TIMEOUT_SEC = WrapperProperty.new(
      :fastest_response_measurement_timeout_sec,
      'Timeout in seconds for one response time measurement round trip. A shorter read_timeout (MySQL drivers) or ' \
      'pg_query_timeout_sec (PostgreSQL) set on the connection itself is kept. The MySQL drivers ' \
      'take whole seconds, so a fraction is rounded up (0.5 becomes 1). 0 sets none, leaving the connection\'s own ' \
      'timeouts or the 5-second monitoring default.',
      default_value: 10.0, type: Float, validator: NON_NEGATIVE_FLOAT
    )
    # -- Failover --
    FAILOVER_TIMEOUT_SEC = WrapperProperty.new(
      :failover_timeout_sec,
      'Maximum allowed time in seconds for the failover process.',
      default_value: 300.0,
      type: Float,
      validator: POSITIVE_FLOAT
    )
    FAILOVER_MODE = WrapperProperty.new(
      :failover_mode,
      'Set the desired instance role to target during failover.',
      default_value: nil,
      type: String
    )
    FAILOVER_READER_HOST_SELECTOR_STRATEGY = WrapperProperty.new(
      :failover_reader_host_selector_strategy,
      'The strategy that should be used to select a new reader host while opening a new connection.',
      default_value: 'random',
      type: String
    )
    ENABLE_CONNECT_FAILOVER = WrapperProperty.new(
      :enable_connect_failover,
      'Enable/disable cluster-aware failover if the initial connection fails due to a network exception.',
      default_value: false,
      type: :boolean
    )

    # -- GDB Failover --
    IN_HOME_FAILOVER_MODE = WrapperProperty.new(
      :in_home_failover_mode,
      'GDB-only: the host role to target during failover while the GDB primary region is the home region. ' \
      'Valid values are strict_writer, strict_home_reader, strict_out_of_home_reader, strict_any_reader, ' \
      'home_reader_or_writer, out_of_home_reader_or_writer, and any_reader_or_writer.',
      default_value: nil,
      type: String
    )
    OUT_OF_HOME_FAILOVER_MODE = WrapperProperty.new(
      :out_of_home_failover_mode,
      'GDB-only: the host role to target during failover while the GDB primary region is not the home region. ' \
      'Accepts the same values as in_home_failover_mode.',
      default_value: nil,
      type: String
    )
    FAILOVER_HOME_REGION = WrapperProperty.new(
      :failover_home_region,
      'GDB-only: the AWS region the application runs in, e.g. us-east-1. Determines which of ' \
      'in_home_failover_mode and out_of_home_failover_mode applies: the in-home mode is used while the GDB ' \
      'primary is in this region, and the out-of-home mode is used while it is not. Defaults to the region ' \
      'parsed from the connection endpoint, and is required when the endpoint carries no region, e.g. a global ' \
      'endpoint, an IP address, or a custom domain.',
      default_value: nil,
      type: String
    )

    # -- Topology Monitoring --
    CLUSTER_INSTANCE_HOST_PATTERN = WrapperProperty.new(
      :cluster_instance_host_pattern,
      'Instance endpoint pattern with ? placeholder. Required for IP/custom domain connections.',
      default_value: nil,
      type: String
    )
    GLOBAL_CLUSTER_INSTANCE_HOST_PATTERNS = WrapperProperty.new(
      :global_cluster_instance_host_patterns,
      'Comma-separated list of region-prefixed instance patterns for Global Aurora Databases.',
      default_value: nil,
      type: String
    )
    CLUSTER_TOPOLOGY_REFRESH_RATE_SEC = WrapperProperty.new(
      :cluster_topology_refresh_rate_sec,
      'Cluster topology refresh rate in seconds',
      default_value: 5.0,
      type: Float,
      validator: POSITIVE_FLOAT
    )
    CLUSTER_TOPOLOGY_HIGH_REFRESH_RATE_SEC = WrapperProperty.new(
      :cluster_topology_high_refresh_rate_sec,
      'Cluster topology high refresh rate in seconds (used post-failover)',
      default_value: 0.1,
      type: Float,
      validator: POSITIVE_FLOAT
    )
    CLUSTER_TOPOLOGY_MAX_INSTANCE_MONITORS = WrapperProperty.new(
      :cluster_topology_max_instance_monitors,
      'Maximum number of parallel instance monitors during topology updates',
      default_value: 16,
      type: Integer
    )

    PG_QUERY_TIMEOUT_SEC = WrapperProperty.new(
      :pg_query_timeout_sec,
      'PostgreSQL only: client-side timeout in seconds for the wrapper\'s own queries (topology, host role, ' \
      'dialect detection, Blue/Green status, failover ROLLBACK, KMS key store). It never applies to application ' \
      'queries. The wait is on the socket, so it detects a database that stops answering even behind a TCP proxy. ' \
      'On expiry the query fails as a connection error; a connection the wrapper opened itself is closed, while the ' \
      'application\'s connection is left open for its owner. The timeout is one deadline for the whole query, not ' \
      'reset as data arrives. Must be between 0 and 900 (15 minutes); 0 disables it. The topology monitor and the ' \
      'Blue/Green monitors use this value when it is set and otherwise 5 seconds; override them with ' \
      'topology_monitoring_pg_query_timeout_sec and bg_monitoring_pg_query_timeout_sec.',
      default_value: 0.0, type: Float, validator: PG_QUERY_TIMEOUT_SEC_VALIDATOR
    )

    # -- Blue/Green --
    BGD_ID = WrapperProperty.new(:bgd_id, 'Blue/Green Deployment identifier that helps the driver to distinguish different deployments.',
                                 default_value: '1', type: String)
    BG_CONNECT_TIMEOUT_SEC = WrapperProperty.new(:bg_connect_timeout_sec, 'Blue/Green connect timeout in seconds',
                                                 default_value: 30.0, type: Float, validator: POSITIVE_FLOAT)
    BG_INTERVAL_BASELINE_SEC = WrapperProperty.new(:bg_baseline_sec,
                                                   'Baseline Blue/Green Deployment status checking interval (in seconds).',
                                                   default_value: 60.0, type: Float, validator: POSITIVE_FLOAT)
    BG_INTERVAL_INCREASED_SEC = WrapperProperty.new(:bg_increased_sec,
                                                    'Increased Blue/Green Deployment status checking interval (in seconds).',
                                                    default_value: 1.0, type: Float, validator: POSITIVE_FLOAT)
    BG_INTERVAL_HIGH_SEC = WrapperProperty.new(:bg_high_sec, 'High Blue/Green Deployment status checking interval (in seconds).',
                                               default_value: 0.1, type: Float, validator: POSITIVE_FLOAT)
    BG_SWITCHOVER_TIMEOUT_SEC = WrapperProperty.new(:bg_switchover_timeout_sec, 'Blue/Green Deployment switchover timeout (in seconds).',
                                                    default_value: 180.0, type: Float, validator: POSITIVE_FLOAT)
    BG_DROP_BLUE_CONNECTIONS = WrapperProperty.new(
      :bg_drop_blue_connections,
      'Whether to invalidate connections that were opened to the old blue environment once a Blue/Green ' \
      'switchover completes. When enabled, the next use of such a connection closes it: with the failover ' \
      'plugin enabled it reconnects through Blue/Green routing and raises FailoverSuccessError, and without ' \
      'failover the driver raises its closed-connection error. Either way the caller gets an explicit error ' \
      'instead of a stale read from old blue.',
      default_value: true, type: :boolean
    )

    # -- IAM Authentication --
    IAM_HOST = WrapperProperty.new(:iam_host, 'Overrides the host used to generate the IAM token', default_value: nil, type: String)
    IAM_PORT = WrapperProperty.new(:iam_port, 'Overrides the port used to generate the IAM token', default_value: nil, type: Integer)
    IAM_REGION = WrapperProperty.new(:iam_region, 'Overrides the AWS region used to generate the IAM token', default_value: nil,
                                                                                                             type: String)
    IAM_EXPIRATION_SEC = WrapperProperty.new(:iam_expiration_sec,
                                             'IAM token cache expiration in seconds.',
                                             default_value: IAM_MAX_EXPIRATION_SEC, type: Float, validator: IAM_EXPIRATION_SEC_BOUND)
    IAM_ACCESS_TOKEN_PROPERTY_NAME = WrapperProperty.new(:iam_access_token_property_name, 'Property name used to pass the IAM token',
                                                         default_value: :password, type: Symbol)

    # -- Federated / Okta Authentication (SAML) --
    IDP_ENDPOINT = WrapperProperty.new(:idp_endpoint, 'The hosting URL of the Identity Provider', default_value: nil, type: String)
    IDP_PORT = WrapperProperty.new(:idp_port, 'The hosting port of the Identity Provider', default_value: 443, type: Integer)
    IDP_USERNAME = WrapperProperty.new(:idp_username, 'The federated user name', default_value: nil, type: String)
    IDP_PASSWORD = WrapperProperty.new(:idp_password, 'The federated user password', default_value: nil, type: String)
    IAM_ROLE_ARN = WrapperProperty.new(:iam_role_arn, 'The ARN of the IAM Role that is to be assumed', default_value: nil, type: String)
    IAM_IDP_ARN = WrapperProperty.new(:iam_idp_arn, 'The ARN of the Identity Provider', default_value: nil, type: String)
    RP_IDENTIFIER = WrapperProperty.new(:rp_identifier, 'The relying party identifier', default_value: 'urn:amazon:webservices',
                                                                                        type: String)
    DB_USER = WrapperProperty.new(:db_user, 'The database user used to access the database', default_value: nil, type: String)
    SSL_INSECURE = WrapperProperty.new(:ssl_insecure, "Whether the IdP server's TLS certificate chain should not be verified",
                                       default_value: false, type: :boolean)
    APP_ID = WrapperProperty.new(:app_id, 'The ID of the AWS application configured on Okta', default_value: nil, type: String)
    HTTP_CLIENT_SOCKET_TIMEOUT_SEC = WrapperProperty.new(:http_client_socket_timeout_sec,
                                                         'Socket timeout in seconds for IdP HTTP requests',
                                                         default_value: 60.0, type: Float, validator: POSITIVE_FLOAT)
    HTTP_CLIENT_CONNECT_TIMEOUT_SEC = WrapperProperty.new(:http_client_connect_timeout_sec,
                                                          'Connect timeout in seconds for IdP HTTP requests',
                                                          default_value: 60.0, type: Float, validator: POSITIVE_FLOAT)

    # -- Initial Connection Strategy --
    INITIAL_CONNECTION_SUBSTITUTE_HOST = WrapperProperty.new(
      :initial_connection_substitute_host,
      'Role to substitute the endpoint with: writer, reader, any, or none. Auto-detects from endpoint type when not set.',
      default_value: nil, type: String
    )
    INITIAL_CONNECTION_VERIFY_ROLE = WrapperProperty.new(
      :initial_connection_verify_role,
      'Role to verify after connecting: writer, reader, or none. Auto-detects from endpoint type when not set.',
      default_value: nil, type: String
    )
    INITIAL_CONNECTION_HOST_SELECTOR_STRATEGY = WrapperProperty.new(
      :initial_connection_host_selector_strategy,
      'Strategy name for selecting a host when multiple match the substitution role.',
      default_value: 'random', type: String
    )
    INITIAL_CONNECTION_RETRY_TIMEOUT_SEC = WrapperProperty.new(
      :initial_connection_retry_timeout_sec,
      'Maximum time in seconds to retry opening a connection.',
      default_value: 30.0, type: Float, validator: POSITIVE_FLOAT
    )
    INITIAL_CONNECTION_RETRY_INTERVAL_SEC = WrapperProperty.new(
      :initial_connection_retry_interval_sec,
      'Time in seconds between retries when opening a connection.',
      default_value: 1.0, type: Float, validator: POSITIVE_FLOAT
    )
    INITIAL_CONNECTION_WAIT_FOR_TOPOLOGY_SEC = WrapperProperty.new(
      :initial_connection_wait_for_topology_sec,
      'Maximum allowed time, in seconds, to wait for the cluster topology to be fetched before opening a new ' \
      'connection. When set to a value greater than 0 and the topology is not yet available, the plugin ' \
      'will block until the topology has been discovered (or this timeout is reached) instead of falling ' \
      'back to connecting via the initial endpoint in the connection string.',
      default_value: 0.0, type: Float, validator: NON_NEGATIVE_FLOAT
    )
    INITIAL_CONNECTION_INACTIVE_SUBSTITUTE_HOST = WrapperProperty.new(
      :initial_connection_inactive_substitute_host,
      'GDB-only: substitution role for inactive cluster writer endpoints. Valid values are writer or ' \
      'none. When unset, the endpoint is passed through without substitution.',
      default_value: nil, type: String
    )
    INITIAL_CONNECTION_INACTIVE_VERIFY_ROLE = WrapperProperty.new(
      :initial_connection_inactive_verify_role,
      'GDB-only: verification role for inactive cluster writer endpoints. Valid values are writer or ' \
      'none. When unset, no role verification is performed unless a writer was substituted.',
      default_value: nil, type: String
    )
    ACCESSIBLE_REGIONS = WrapperProperty.new(
      :accessible_regions,
      'Comma-separated list of AWS regions accessible by the application. All regions allowed when not set.',
      default_value: nil, type: String
    )

    # -- Connection Lifetime --
    CONNECTION_LIFETIME_SEC = WrapperProperty.new(
      :connection_lifetime_sec,
      'Maximum lifetime of a connection, in seconds. Required by the connection_lifetime plugin.',
      default_value: nil, type: Float, validator: POSITIVE_FLOAT
    )
    CONNECTION_LIFETIME_ACTION = WrapperProperty.new(
      :connection_lifetime_action,
      'What the connection_lifetime plugin does with a connection that reached its maximum lifetime: ' \
      'reconnect or close.',
      default_value: 'reconnect', type: String
    )

    # -- Custom Endpoint --
    CUSTOM_ENDPOINT_INFO_REFRESH_RATE_SEC = WrapperProperty.new(
      :custom_endpoint_info_refresh_rate_sec,
      'How frequently custom endpoint monitors fetch custom endpoint info, in seconds.',
      default_value: 30.0,
      type: Float,
      validator: POSITIVE_FLOAT
    )
    CUSTOM_ENDPOINT_INFO_REFRESH_RATE_BACKOFF_FACTOR = WrapperProperty.new(
      :custom_endpoint_info_refresh_rate_backoff_factor,
      'Exponential backoff factor for the custom endpoint monitor on throttling.',
      default_value: 2,
      type: Integer
    )
    CUSTOM_ENDPOINT_INFO_MAX_REFRESH_RATE_SEC = WrapperProperty.new(
      :custom_endpoint_info_max_refresh_rate_sec,
      'Maximum wait between custom endpoint info fetches, in seconds.',
      default_value: 300.0,
      type: Float,
      validator: POSITIVE_FLOAT
    )
    WAIT_FOR_CUSTOM_ENDPOINT_INFO = WrapperProperty.new(
      :wait_for_custom_endpoint_info,
      'Controls whether to wait for custom endpoint info to become available before connecting or executing a ' \
      'method. Waiting is only necessary if a connection to a given custom endpoint has not been opened or used ' \
      'recently. Note that disabling this may result in occasional connections to instances outside of the ' \
      'custom endpoint.',
      default_value: true,
      type: :boolean
    )
    WAIT_FOR_CUSTOM_ENDPOINT_INFO_TIMEOUT_SEC = WrapperProperty.new(
      :wait_for_custom_endpoint_info_timeout_sec,
      'Maximum time to wait for custom endpoint info, in seconds.',
      default_value: 5.0,
      type: Float,
      validator: POSITIVE_FLOAT
    )
    CUSTOM_ENDPOINT_MONITOR_EXPIRATION_SEC = WrapperProperty.new(
      :custom_endpoint_monitor_expiration_sec,
      'How long a monitor runs without use before expiring, in seconds.',
      default_value: 900.0,
      type: Float,
      validator: POSITIVE_FLOAT
    )
    CUSTOM_ENDPOINT_REGION = WrapperProperty.new(
      :custom_endpoint_region,
      'Region of the custom endpoint. Parsed from the URL when not specified.',
      default_value: nil,
      type: String
    )

    # -- Secrets Manager --
    SECRET_ID = WrapperProperty.new(
      :secret_id, 'The name or ARN of the secret to retrieve', default_value: nil, type: String
    )
    SECRET_REGION = WrapperProperty.new(
      :secret_region, 'AWS region for Secrets Manager API calls', default_value: nil, type: String
    )
    SECRET_ENDPOINT = WrapperProperty.new(
      :secret_endpoint, 'Custom endpoint URL for Secrets Manager', default_value: nil, type: String
    )
    SECRET_USERNAME_KEY = WrapperProperty.new(
      :secret_username_key, 'JSON key containing the username in the secret',
      default_value: 'username', type: String
    )
    SECRET_PASSWORD_KEY = WrapperProperty.new(
      :secret_password_key, 'JSON key containing the password in the secret',
      default_value: 'password', type: String
    )
    SECRET_EXPIRATION_SEC = WrapperProperty.new(
      :secret_expiration_sec, 'Cached secret expiration in seconds (minimum: 300)',
      default_value: 870.0, type: Float, validator: POSITIVE_FLOAT
    )
    SECRET_ROTATION_RETRY_TIMEOUT_SEC = WrapperProperty.new(
      :secret_rotation_retry_timeout_sec,
      'Max time in seconds to retry connecting during a secret rotation window (0 = disabled)',
      default_value: 0.0, type: Float, validator: NON_NEGATIVE_FLOAT
    )
    SECRET_ROTATION_RETRY_BASE_DELAY_SEC = WrapperProperty.new(
      :secret_rotation_retry_base_delay_sec,
      'Base delay in seconds for exponential backoff during rotation retry',
      default_value: 0.5, type: Float, validator: POSITIVE_FLOAT
    )

    # -- KMS Encryption --
    ENCRYPTION_KMS_REGION = WrapperProperty.new(
      :encryption_kms_region,
      'AWS region for KMS calls made by the kms_encryption plugin. Required: falls back to the ' \
      'AWS_REGION or AWS_DEFAULT_REGION environment variable, and is rejected if none is set.',
      default_value: nil, type: String
    )
    ENCRYPTION_KMS_ENDPOINT = WrapperProperty.new(
      :encryption_kms_endpoint, 'Custom endpoint URL for KMS', default_value: nil, type: String
    )
    ENCRYPTION_ALLOWED_MASTER_KEY_ARNS = WrapperProperty.new(
      :encryption_allowed_master_key_arns,
      'The KMS master keys the kms_encryption plugin may use, as a comma-separated string or an array. ' \
      'Required by the plugin. Each entry must match a key_storage.master_key_arn value exactly; a stored ' \
      'data key that names any other master key (or none) is refused before KMS is called.',
      default_value: nil
    )
    ENCRYPTION_METADATA_SCHEMA = WrapperProperty.new(
      :encryption_metadata_schema,
      'Schema holding the encryption_metadata and key_storage tables',
      default_value: 'encrypt', type: String
    )
    ENCRYPTION_METADATA_CACHE_ENABLED = WrapperProperty.new(
      :encryption_metadata_cache_enabled,
      'Cache the kms_encryption metadata in memory instead of querying it per statement',
      default_value: true, type: :boolean
    )
    ENCRYPTION_METADATA_CACHE_EXPIRATION_SEC = WrapperProperty.new(
      :encryption_metadata_cache_expiration_sec,
      'How long cached kms_encryption metadata stays valid, in seconds',
      default_value: 3600.0, type: Float, validator: POSITIVE_FLOAT
    )
    ENCRYPTION_METADATA_CACHE_REFRESH_INTERVAL_SEC = WrapperProperty.new(
      :encryption_metadata_cache_refresh_interval_sec,
      'How often the kms_encryption metadata is refreshed in the background, in seconds (0 disables background refresh)',
      default_value: 300.0, type: Float, validator: NON_NEGATIVE_FLOAT
    )
    ENCRYPTION_KEY_MANAGEMENT_MAX_RETRIES = WrapperProperty.new(
      :encryption_key_management_max_retries,
      'Maximum number of retries for throttled or failed KMS calls',
      default_value: 3, type: Integer, validator: NON_NEGATIVE_INTEGER
    )
    ENCRYPTION_KEY_MANAGEMENT_RETRY_BACKOFF_BASE_SEC = WrapperProperty.new(
      :encryption_key_management_retry_backoff_base_sec,
      'Base delay in seconds for the exponential backoff between KMS retries',
      default_value: 0.1, type: Float, validator: POSITIVE_FLOAT
    )
    ENCRYPTION_AUDIT_LOGGING_ENABLED = WrapperProperty.new(
      :encryption_audit_logging_enabled,
      'Log an audit record for every key management, kms_encryption, and decryption operation',
      default_value: false, type: :boolean
    )
    ENCRYPTION_RETURN_UNVERIFIED_DATA = WrapperProperty.new(
      :encryption_return_unverified_data,
      'On read, return a value as it is stored when it cannot be confirmed to be valid encrypted data ' \
      '(too short to be a payload, or a failed HMAC) instead of raising. Intended only for reading data ' \
      'written before kms_encryption was enabled. MUST NOT be enabled in production: it lets unverified ' \
      'data reach the application. A value that verifies but cannot be decrypted still raises.',
      default_value: false, type: :boolean
    )
    ENCRYPTION_DATA_KEY_CACHE_ENABLED = WrapperProperty.new(
      :encryption_data_key_cache_enabled,
      'Cache decrypted data keys in memory to avoid a KMS Decrypt call per statement',
      default_value: true, type: :boolean
    )
    ENCRYPTION_DATA_KEY_CACHE_MAX_SIZE = WrapperProperty.new(
      :encryption_data_key_cache_max_size,
      'Maximum number of decrypted data keys held in memory',
      default_value: 1000, type: Integer, validator: POSITIVE_INTEGER
    )
    ENCRYPTION_DATA_KEY_CACHE_EXPIRATION_SEC = WrapperProperty.new(
      :encryption_data_key_cache_expiration_sec,
      'How long a decrypted data key stays cached, in seconds',
      default_value: 300.0, type: Float, validator: POSITIVE_FLOAT
    )

    # Built once at load time from constants — used by parser to split props
    KNOWN_PROPERTIES = constants
                       .filter_map { |c| const_get(c) if const_get(c).is_a?(WrapperProperty) }
                       .to_h { |prop| [prop.name, prop] }
                       .freeze

    # Known prefixes for internal connection overrides. Each prefix maps to a key
    # used in ConnectionConfig#prefixed_wrapper_config and ConnectionConfig#prefixed_driver_config.
    # Plugins define their own prefix here.
    TOPOLOGY_MONITORING_PREFIX = 'topology_monitoring_'
    BG_MONITORING_PROPERTY_PREFIX = 'bg_monitoring_'
    FRT_MONITORING_PREFIX = 'frt_monitoring_'

    KNOWN_PREFIXES = [
      TOPOLOGY_MONITORING_PREFIX,
      BG_MONITORING_PROPERTY_PREFIX,
      FRT_MONITORING_PREFIX
    ].freeze

    BG_STORAGE_NAMESPACE = '941d00a8-8238-4f7d-bf59-771bff783a8e'

    def self.wrapper_property?(key)
      KNOWN_PROPERTIES.key?(key.to_sym)
    end
  end
end
