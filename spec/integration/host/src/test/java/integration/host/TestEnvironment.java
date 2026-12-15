/*
 * Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License").
 * You may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package integration.host;

import static org.junit.jupiter.api.Assertions.assertEquals;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.databind.ObjectMapper;
import eu.rekawek.toxiproxy.ToxiproxyClient;
import integration.DatabaseEngine;
import integration.DatabaseEngineDeployment;
import integration.DriverHelper;
import integration.TestDatabaseInfo;
import integration.TestEnvironmentFeatures;
import integration.TestEnvironmentInfo;
import integration.TestEnvironmentRequest;
import integration.TestInstanceInfo;
import integration.TestProxyDatabaseInfo;
import integration.TestTelemetryInfo;
import integration.host.TestEnvironmentConfiguration;
import integration.host.TestEnvironmentProvider.EnvPreCreateInfo;
import integration.util.AuroraTestUtility;
import integration.util.ContainerHelper;
import integration.util.ContainerImages;
import java.io.IOException;
import java.net.URISyntaxException;
import java.net.UnknownHostException;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Random;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.logging.Logger;
import org.testcontainers.containers.GenericContainer;
import org.testcontainers.containers.Network;
import org.testcontainers.containers.ToxiproxyContainer;
import org.testcontainers.shaded.org.apache.commons.lang3.NotImplementedException;
import org.testcontainers.utility.MountableFile;
import software.amazon.awssdk.auth.credentials.AwsCredentialsProvider;
import software.amazon.awssdk.auth.credentials.DefaultCredentialsProvider;
import software.amazon.awssdk.regions.Region;
import software.amazon.awssdk.services.rds.RdsClient;
import software.amazon.awssdk.services.rds.model.BlueGreenDeployment;
import software.amazon.awssdk.services.rds.model.DBCluster;
import software.amazon.awssdk.services.rds.model.DBClusterMember;
import software.amazon.awssdk.services.rds.model.DBInstance;
import software.amazon.awssdk.services.rds.model.DescribeDbClustersRequest;
import software.amazon.awssdk.services.rds.model.DescribeDbClustersResponse;
import software.amazon.awssdk.services.rds.model.DescribeDbInstancesRequest;
import software.amazon.awssdk.services.rds.model.DescribeDbInstancesResponse;
import integration.util.StringUtils;

public class TestEnvironment implements AutoCloseable {

  private static final Logger LOGGER = Logger.getLogger(TestEnvironment.class.getName());
  private static final int NUM_OR_ENV_PRE_CREATE = 1; // create this number of environments in advance

  private static final ExecutorService envPreCreateExecutor = Executors.newCachedThreadPool();

  private static final String DATABASE_CONTAINER_NAME_PREFIX = "database-container-";
  private static final String TEST_CONTAINER_NAME = "test-container";
  private static final String TELEMETRY_XRAY_CONTAINER_NAME = "xray-daemon";
  private static final String TELEMETRY_OTLP_CONTAINER_NAME = "otlp-daemon";
  private static final String PROXIED_DOMAIN_NAME_SUFFIX = ".proxied";
  private static final String DEFAULT_AWS_REGION = "us-east-2";
  protected static final int PROXY_CONTROL_PORT = 8474;
  protected static final int PROXY_PORT = 8666;

  // Endpoint-type prefixes used by obfuscateEndpoint, longest first so a cluster-custom-/cluster-ro-
  // endpoint keeps its marker rather than collapsing to "cluster-***". ".global-" covers the Aurora
  // GDB writer endpoint.
  private static final String[] ENDPOINT_ROLE_PREFIXES =
      {".cluster-custom-", ".cluster-ro-", ".cluster-", ".global-"};

  // Masks the account-identifying portion of an RDS endpoint (resource id, region, and DNS suffix),
  // keeping only the leading label(s) that identify the endpoint's role. Examples:
  //   "name.cluster-abc123.us-east-2.rds.amazonaws.com"     -> "name.cluster-***"
  //   "gdb-abc.global-xyz123.global.rds.amazonaws.com"      -> "gdb-abc.global-***"
  //   "instance-1.abc123.us-east-2.rds.amazonaws.com"       -> "instance-1.***"
  // A null/blank or non-RDS host is returned unchanged. A trailing ".proxied" marker is preserved.
  private static String obfuscateEndpoint(String host) {
    if (host == null || host.isEmpty()) {
      return host;
    }
    String suffix = "";
    String core = host;
    if (core.endsWith(PROXIED_DOMAIN_NAME_SUFFIX)) {
      suffix = PROXIED_DOMAIN_NAME_SUFFIX;
      core = core.substring(0, core.length() - suffix.length());
    }
    if (!core.contains(".rds.amazonaws.com")) {
      return host;
    }
    for (String prefix : ENDPOINT_ROLE_PREFIXES) {
      int idx = core.indexOf(prefix);
      if (idx >= 0) {
        return core.substring(0, idx) + prefix + "***" + suffix;
      }
    }
    int firstDot = core.indexOf(".");
    String label = firstDot >= 0 ? core.substring(0, firstDot) : core;
    return label + ".***" + suffix;
  }

  // Valkey cache
  private static final String VALKEY_CONTAINER_NAME_PREFIX = "valkey-container-";
  private static final String VALKEY_SERVER_ADDRESS_PREFIX = "valkey-server-address-";

  private static final TestEnvironmentConfiguration config = new TestEnvironmentConfiguration();
  private static final boolean USE_OTLP_CONTAINER_FOR_TRACES = true;

  private static final AtomicInteger ipAddressUsageRefCount = new AtomicInteger(0);

  private final TestEnvironmentInfo info =
      new TestEnvironmentInfo(); // only this info is passed to test container

  // The following variables are local to host portion of test environment. They are not shared with a
  // test container.

  private int numOfInstances;
  private boolean reuseDb;
  private String rdsDbName; // "cluster-mysql", "instance-name", "rds-multi-az-cluster-name"
  private String rdsDbDomain; // "XYZ.us-west-2.rds.amazonaws.com"
  private String rdsEndpoint; // "https://rds-int.amazon.com"

  private String awsAccessKeyId;
  private String awsSecretAccessKey;
  private String awsSessionToken;
  private String kmsKeyId;

  private GenericContainer<?> testContainer;
  private final ArrayList<GenericContainer<?>> databaseContainers = new ArrayList<>();
  private final ArrayList<GenericContainer<?>> valkeyContainers = new ArrayList<>();
  private ArrayList<ToxiproxyContainer> proxyContainers;
  private GenericContainer<?> telemetryXRayContainer;
  private GenericContainer<?> telemetryOtlpContainer;

  private String runnerIP;

  private final Network network = Network.newNetwork();

  private AuroraTestUtility auroraUtil;

  private TestEnvironment(TestEnvironmentRequest request) {
    this.info.setRequest(request);
  }

  public static TestEnvironment build(TestEnvironmentRequest request) throws IOException, URISyntaxException {
    LOGGER.finest("Building test env: " + request.getEnvPreCreateIndex());
    preCreateEnvironment(request.getEnvPreCreateIndex());

    TestEnvironment env;

    DatabaseEngineDeployment deployment = request.getDatabaseEngineDeployment();
    switch (deployment) {
      case DOCKER:
        env = new TestEnvironment(request);
        initDatabaseParams(env);
        createDatabaseContainers(env);
        createValkeyCacheContainer(env);

        if (request.getFeatures().contains(TestEnvironmentFeatures.IAM)) {
          throw new UnsupportedOperationException(TestEnvironmentFeatures.IAM.toString());
        }

        if (request.getFeatures().contains(TestEnvironmentFeatures.FAILOVER_SUPPORTED)) {
          throw new UnsupportedOperationException(
              TestEnvironmentFeatures.FAILOVER_SUPPORTED.toString());
        }

        if (request.getFeatures().contains(TestEnvironmentFeatures.BLUE_GREEN_DEPLOYMENT)) {
          throw new UnsupportedOperationException(
              TestEnvironmentFeatures.BLUE_GREEN_DEPLOYMENT.toString());
        }

        break;
      case AURORA:
      case RDS_MULTI_AZ_CLUSTER:
      case RDS_MULTI_AZ_INSTANCE:
        env = createAuroraOrMultiAzEnvironment(request);

        if (request.getFeatures().contains(TestEnvironmentFeatures.BLUE_GREEN_DEPLOYMENT)) {
          createBlueGreenDeployment(env);
        }

        break;

      case AURORA_GLOBAL:
        env = createGlobalDatabaseEnvironment(request);
        break;

      default:
        throw new NotImplementedException(request.getDatabaseEngineDeployment().toString());
    }

    try {
      if (request.getFeatures().contains(TestEnvironmentFeatures.NETWORK_OUTAGES_ENABLED)) {
        createProxyContainers(env);
      }

      if (!USE_OTLP_CONTAINER_FOR_TRACES
          && request.getFeatures().contains(TestEnvironmentFeatures.TELEMETRY_TRACES_ENABLED)) {
        createTelemetryXRayContainer(env);
      }

      if ((USE_OTLP_CONTAINER_FOR_TRACES
          && request.getFeatures().contains(TestEnvironmentFeatures.TELEMETRY_TRACES_ENABLED))
          || request.getFeatures().contains(TestEnvironmentFeatures.TELEMETRY_METRICS_ENABLED)) {
        createTelemetryOtlpContainer(env);
      }

      createTestContainer(env);
    } catch (Exception e) {
      try {
        env.close();
      } catch (Exception closeEx) {
        e.addSuppressed(closeEx);
      }
      throw e;
    }

    return env;
  }

  private static void cleanUp(TestEnvironment env) {
    DatabaseEngineDeployment deployment = env.info.getRequest().getDatabaseEngineDeployment();
    if (deployment == DatabaseEngineDeployment.AURORA
        || deployment == DatabaseEngineDeployment.AURORA_GLOBAL
        || deployment == DatabaseEngineDeployment.RDS
        || deployment == DatabaseEngineDeployment.RDS_MULTI_AZ_INSTANCE
        || deployment == DatabaseEngineDeployment.RDS_MULTI_AZ_CLUSTER) {
      // These environment require creating external database cluster that should be publicly available.
      // Corresponding AWS Security Groups should be configured and the test task runner IP address
      // should be whitelisted.

      if (env.info.getRequest().getFeatures().contains(TestEnvironmentFeatures.AWS_CREDENTIALS_ENABLED)) {
        env.auroraUtil.testBlueGreenDeploymentsCleanUp();
        env.auroraUtil.testClustersCleanUp();
        env.auroraUtil.testInstancesCleanUp();
        env.auroraUtil.testClusterParameterGroupsCleanUp();
        env.auroraUtil.securityGroupRulesCleanUp();
      }
    }
  }

  private static void authorizeRunnerIpAddress(TestEnvironment env) {
    DatabaseEngineDeployment deployment = env.info.getRequest().getDatabaseEngineDeployment();
    if (deployment == DatabaseEngineDeployment.AURORA
        || deployment == DatabaseEngineDeployment.AURORA_GLOBAL
        || deployment == DatabaseEngineDeployment.RDS
        || deployment == DatabaseEngineDeployment.RDS_MULTI_AZ_INSTANCE
        || deployment == DatabaseEngineDeployment.RDS_MULTI_AZ_CLUSTER) {
      // These environment require creating external database cluster that should be publicly available.
      // Corresponding AWS Security Groups should be configured and the test task runner IP address
      // should be whitelisted.

      if (env.info.getRequest().getFeatures().contains(TestEnvironmentFeatures.AWS_CREDENTIALS_ENABLED)) {
        if (ipAddressUsageRefCount.incrementAndGet() == 1) {
          authorizeIP(env);
        } else {
          LOGGER.finest("IP usage count: " + ipAddressUsageRefCount.get());
        }
      }
    }
  }

  private static TestEnvironment createAuroraOrMultiAzEnvironment(TestEnvironmentRequest request) {

    EnvPreCreateInfo preCreateInfo =
        TestEnvironmentProvider.preCreateInfos.get(request.getEnvPreCreateIndex());

    if (preCreateInfo.envPreCreateFuture != null) {
      /*
       This environment has being created in advance.
       We need to wait for results and apply details of newly created environment to the current
       environment.
      */
      Object result;
      try {
        // Effectively waits till the future completes and returns results.
        final long startTime = System.nanoTime();
        result = preCreateInfo.envPreCreateFuture.get();
        final long duration = TimeUnit.NANOSECONDS.toSeconds(System.nanoTime() - startTime);
        LOGGER.finest(() ->
            String.format("Additional wait time for test environment to be ready (pre-create): %d sec", duration));
      } catch (ExecutionException | InterruptedException ex) {
        throw new RuntimeException("Test environment create error.", ex);
      }

      preCreateInfo.envPreCreateFuture = null;

      if (result == null) {
        throw new RuntimeException("Test environment create error. Results are empty.");
      }
      if (result instanceof Exception) {
        throw new RuntimeException((Exception) result);
      }
      if (result instanceof TestEnvironment) {
        TestEnvironment resultTestEnvironment = (TestEnvironment) result;
        final DatabaseEngineDeployment deployment =
            resultTestEnvironment.info.getRequest().getDatabaseEngineDeployment();
        if (deployment == DatabaseEngineDeployment.AURORA
            || deployment == DatabaseEngineDeployment.AURORA_GLOBAL
            || deployment == DatabaseEngineDeployment.RDS_MULTI_AZ_CLUSTER) {
          LOGGER.finer(() -> "Use pre-created DB cluster: " + obfuscateEndpoint(String.format("%s.cluster-%s",
              resultTestEnvironment.rdsDbName, resultTestEnvironment.rdsDbDomain)));
        } else {
          LOGGER.finer(() -> "Use pre-created DB : " + obfuscateEndpoint(String.format("%s.%s",
              resultTestEnvironment.rdsDbName, resultTestEnvironment.rdsDbDomain)));
        }

        return resultTestEnvironment;
      }
      throw new RuntimeException(
          "Test environment create error. Unrecognized result type: " + result.getClass().getName());

    } else {
      TestEnvironment env = new TestEnvironment(request);
      initRandomBase(env);
      initDatabaseParams(env);
      initAwsCredentials(env);

      switch (request.getDatabaseEngineDeployment()) {
        case RDS_MULTI_AZ_INSTANCE:
          initEnv(env);
          cleanUp(env);
          authorizeRunnerIpAddress(env);
          createMultiAzInstance(env);
          configureIamAccess(env);
          break;
        case RDS_MULTI_AZ_CLUSTER:
          initEnv(env);
          cleanUp(env);
          authorizeRunnerIpAddress(env);
          createDbCluster(env);
          configureIamAccess(env);
          break;
        case AURORA:
          initEnv(env);
          cleanUp(env);
          authorizeRunnerIpAddress(env);

          if (!env.reuseDb
              && env.info.getRequest().getFeatures().contains(TestEnvironmentFeatures.BLUE_GREEN_DEPLOYMENT)) {
            createCustomClusterParameterGroup(env);
          }
          if (!env.reuseDb
              && env.info.getClusterParameterGroupName() == null
              && env.info.getRequest().getDatabaseEngine() == DatabaseEngine.MYSQL) {
            createMysqlClusterParameterGroup(env);
          }
          createDbCluster(env);
          configureIamAccess(env);
          break;
        default:
          throw new NotImplementedException(request.getDatabaseEngineDeployment().toString());
      }

      return env;
    }

  }

  private static void createBlueGreenDeployment(TestEnvironment env) {

    if (env.info.getRequest().getDatabaseEngineDeployment() == DatabaseEngineDeployment.AURORA) {
      DBCluster clusterInfo = env.auroraUtil.getClusterInfo(env.rdsDbName);
      if (env.reuseDb) {
        BlueGreenDeployment bgDeployment = env.auroraUtil.getBlueGreenDeploymentBySource(clusterInfo.dbClusterArn());
        if (bgDeployment != null) {
          env.info.setBlueGreenDeploymentId(bgDeployment.blueGreenDeploymentIdentifier());
          waitForBlueGreenClustersHaveRightState(env, bgDeployment);
          return;
        }
      }

      // otherwise, create a new BG deployment
      final String blueGreenId = env.auroraUtil.createBlueGreenDeployment(
          env.rdsDbName, clusterInfo.dbClusterArn());
      env.info.setBlueGreenDeploymentId(blueGreenId);

      BlueGreenDeployment bgDeployment = env.auroraUtil.getBlueGreenDeployment(blueGreenId);
      if (bgDeployment != null) {
        waitForBlueGreenClustersHaveRightState(env, bgDeployment);
      }

    } else if (env.info.getRequest().getDatabaseEngineDeployment() == DatabaseEngineDeployment.RDS_MULTI_AZ_INSTANCE) {
      DBInstance instanceInfo = env.auroraUtil.getRdsInstanceInfo(env.rdsDbName);
      if (env.reuseDb) {
        BlueGreenDeployment bgDeployment = env.auroraUtil.getBlueGreenDeploymentBySource(instanceInfo.dbInstanceArn());
        if (bgDeployment != null) {
          env.info.setBlueGreenDeploymentId(bgDeployment.blueGreenDeploymentIdentifier());
          waitForBlueGreenInstancesHaveRightState(env, bgDeployment);
          return;
        }
      }

      // otherwise, create a new BG deployment
      final String blueGreenId = env.auroraUtil.createBlueGreenDeployment(
          env.rdsDbName, instanceInfo.dbInstanceArn());
      env.info.setBlueGreenDeploymentId(blueGreenId);

      BlueGreenDeployment bgDeployment = env.auroraUtil.getBlueGreenDeployment(blueGreenId);
      if (bgDeployment != null) {
        waitForBlueGreenInstancesHaveRightState(env, bgDeployment);
      }

    } else {
      LOGGER.warning("BG Deployments are supported for RDS MultiAz Instances and Aurora clusters only."
          + " Proceed without creating BG Deployment.");
    }
  }

  private static void waitForBlueGreenClustersHaveRightState(TestEnvironment env, BlueGreenDeployment bgDeployment) {

    DBCluster blueClusterInfo = env.auroraUtil.getClusterByArn(bgDeployment.source());
    if (blueClusterInfo != null) {
      try {
        env.auroraUtil.waitUntilClusterHasRightState(blueClusterInfo.dbClusterIdentifier());
      } catch (InterruptedException ex) {
        Thread.currentThread().interrupt();
        throw new RuntimeException(ex);
      }
    }

    DBCluster greenClusterInfo = env.auroraUtil.getClusterByArn(bgDeployment.target());
    if (greenClusterInfo != null) {
      try {
        env.auroraUtil.waitUntilClusterHasRightState(greenClusterInfo.dbClusterIdentifier());
      } catch (InterruptedException ex) {
        Thread.currentThread().interrupt();
        throw new RuntimeException(ex);
      }

      // Authorize the runner IP in the GREEN cluster's security groups. Initial setup only authorizes
      // the blue cluster's SGs (see the cluster-SG authorization after authorizeRunnerIpAddress); the
      // green clone can carry a different SG membership, so without this the runner's connection to the
      // green endpoint is dropped (TCP connect timeout) when the test enumerates green instances.
      // Not revoked on teardown: the blue cluster-SG authorizations are not revoked either, and IP
      // de-authorization is currently disabled wholesale (see deAuthorizeIP's TODO: TEMPORARY), so this
      // stays symmetric with blue. When IP de-authorization is re-enabled, revoke the green SGs here too.
      try {
        String runnerIP = env.auroraUtil.getPublicIPAddress();
        if (greenClusterInfo.vpcSecurityGroups() != null) {
          for (software.amazon.awssdk.services.rds.model.VpcSecurityGroupMembership sg
              : greenClusterInfo.vpcSecurityGroups()) {
            env.auroraUtil.ec2AuthorizeIPByGroupId(sg.vpcSecurityGroupId(), runnerIP);
          }
        }
      } catch (Exception ex) {
        LOGGER.warning("Failed to authorize runner IP in green cluster security group: " + ex.getMessage());
      }
    }
  }

  private static void waitForBlueGreenInstancesHaveRightState(TestEnvironment env, BlueGreenDeployment bgDeployment) {

    DBInstance blueInstanceInfo = env.auroraUtil.getRdsInstanceInfoByArn(bgDeployment.source());
    if (blueInstanceInfo != null) {
      try {
        env.auroraUtil.waitUntilInstanceHasRightState(
            blueInstanceInfo.dbInstanceIdentifier(), "available");
      } catch (InterruptedException ex) {
        Thread.currentThread().interrupt();
        throw new RuntimeException(ex);
      }
    }

    DBInstance greenInstanceInfo = env.auroraUtil.getRdsInstanceInfoByArn(bgDeployment.target());
    if (greenInstanceInfo != null) {
      try {
        env.auroraUtil.waitUntilInstanceHasRightState(
            greenInstanceInfo.dbInstanceIdentifier(), "available");
      } catch (InterruptedException ex) {
        Thread.currentThread().interrupt();
        throw new RuntimeException(ex);
      }
    }
  }

  private static void createCustomClusterParameterGroup(TestEnvironment env) {
    String groupName = String.format("test-cpg-%s", env.info.getRandomBase());
    String engine = getDbEngine(env.info.getRequest());
    String engineVersion = getDbEngineVersion(engine, env);
    env.auroraUtil.createCustomClusterParameterGroup(
        groupName, engine, engineVersion, env.info.getRequest().getDatabaseEngine());
    env.info.setClusterParameterGroupName(groupName);
  }

  private static void createMysqlClusterParameterGroup(TestEnvironment env) {
    String groupName = String.format("test-mysql-cpg-%s", env.info.getRandomBase());
    String engine = getDbEngine(env.info.getRequest());
    String engineVersion = getDbEngineVersion(engine, env);
    env.auroraUtil.createMysqlClusterParameterGroup(groupName, engine, engineVersion);
    env.info.setClusterParameterGroupName(groupName);
  }

  private static void createValkeyCacheContainer(TestEnvironment env) {
    if (env.info.getRequest().getFeatures().contains(TestEnvironmentFeatures.VALKEY_CACHE)) {
      ContainerHelper containerHelper = new ContainerHelper();
      List<TestInstanceInfo> cacheInstances = env.info.getValkeyServerInfo().getInstances();

      // Instance 0: Create Valkey container WITH authentication + No TLS
      int authInstanceIndex = cacheInstances.size();
      env.info.setValkeyServerUsername("test_cache_user");
      env.info.setValkeyServerPassword("test_cache_password");
      GenericContainer<?> valkeyContainer = containerHelper.createValkeyContainer(
          env.network,
          VALKEY_SERVER_ADDRESS_PREFIX + authInstanceIndex,
          true,
          false);
      env.valkeyContainers.add(valkeyContainer);
      valkeyContainer.start();
      cacheInstances.add(new TestInstanceInfo(
          VALKEY_CONTAINER_NAME_PREFIX + authInstanceIndex,
          VALKEY_SERVER_ADDRESS_PREFIX + authInstanceIndex,
          6379));

      // Instance 1: Create Valkey container WITHOUT authentication (default user, no password) + No TLS
      int noAuthInstanceIndex = cacheInstances.size();
      GenericContainer<?> valkeyContainerNoAuth = containerHelper.createValkeyContainer(
          env.network,
          VALKEY_SERVER_ADDRESS_PREFIX + noAuthInstanceIndex,
          false,
          false);
      env.valkeyContainers.add(valkeyContainerNoAuth);
      valkeyContainerNoAuth.start();
      cacheInstances.add(new TestInstanceInfo(
          VALKEY_CONTAINER_NAME_PREFIX + noAuthInstanceIndex,
          VALKEY_SERVER_ADDRESS_PREFIX + noAuthInstanceIndex,
          6379));

      // Instance 2: Create Valkey container WITH Auth + TLS
      int tlsAuthInstanceIndex = cacheInstances.size();
      GenericContainer<?> valkeyContainerTlsAuth = containerHelper.createValkeyContainer(
          env.network,
          VALKEY_SERVER_ADDRESS_PREFIX + tlsAuthInstanceIndex,
          true,
          true);
      env.valkeyContainers.add(valkeyContainerTlsAuth);
      valkeyContainerTlsAuth.start();
      cacheInstances.add(new TestInstanceInfo(
          VALKEY_CONTAINER_NAME_PREFIX + tlsAuthInstanceIndex,
          VALKEY_SERVER_ADDRESS_PREFIX + tlsAuthInstanceIndex,
          6380));  // TLS port

      // Instance 3: Create Valkey container WITHOUT Auth + TLS
      int tlsNoAuthInstanceIndex = cacheInstances.size();
      GenericContainer<?> valkeyContainerTlsNoAuth = containerHelper.createValkeyContainer(
          env.network,
          VALKEY_SERVER_ADDRESS_PREFIX + tlsNoAuthInstanceIndex,
          false,
          true);
      env.valkeyContainers.add(valkeyContainerTlsNoAuth);
      valkeyContainerTlsNoAuth.start();
      cacheInstances.add(new TestInstanceInfo(
          VALKEY_CONTAINER_NAME_PREFIX + tlsNoAuthInstanceIndex,
          VALKEY_SERVER_ADDRESS_PREFIX + tlsNoAuthInstanceIndex,
          6380));  // TLS port
    }
  }

  private static void createDatabaseContainers(TestEnvironment env) {
    ContainerHelper containerHelper = new ContainerHelper();

    switch (env.info.getRequest().getDatabaseInstances()) {
      case SINGLE_INSTANCE:
        env.numOfInstances = 1;
        break;
      case MULTI_INSTANCE:
        env.numOfInstances = env.info.getRequest().getNumOfInstances();
        if (env.numOfInstances < 1 || env.numOfInstances > 15) {
          LOGGER.warning(
              env.numOfInstances + " instances were requested but the requested number must be "
                  + "between 1 and 15. 5 instances will be used as a default.");
          env.numOfInstances = 5;
        }
        break;
      default:
        throw new NotImplementedException(env.info.getRequest().getDatabaseInstances().toString());
    }

    switch (env.info.getRequest().getDatabaseEngine()) {
      case MYSQL:
        for (int i = 1; i <= env.numOfInstances; i++) {
          GenericContainer<?> dbContainer =
              containerHelper.createMysqlContainer(
                  env.network,
                  DATABASE_CONTAINER_NAME_PREFIX + i,
                  env.info.getDatabaseInfo().getDefaultDbName(),
                  env.info.getDatabaseInfo().getUsername(),
                  env.info.getDatabaseInfo().getPassword());
          env.databaseContainers.add(dbContainer);
          dbContainer.start();

          env.info
              .getDatabaseInfo()
              .getInstances()
              .add(
                  new TestInstanceInfo(
                      DATABASE_CONTAINER_NAME_PREFIX + i,
                      DATABASE_CONTAINER_NAME_PREFIX + i,
                      3306));
        }
        break;

      case PG:
        for (int i = 1; i <= env.numOfInstances; i++) {

          GenericContainer<?> dbContainer = containerHelper.createPostgresContainer(
                        env.network,
                        DATABASE_CONTAINER_NAME_PREFIX + i,
                        env.info.getDatabaseInfo().getDefaultDbName(),
                        env.info.getDatabaseInfo().getUsername(),
                        env.info.getDatabaseInfo().getPassword());

          env.databaseContainers.add(dbContainer);
          dbContainer.start();

          env.info
              .getDatabaseInfo()
              .getInstances()
              .add(
                  new TestInstanceInfo(
                      DATABASE_CONTAINER_NAME_PREFIX + i,
                      DATABASE_CONTAINER_NAME_PREFIX + i,
                      5432));
        }
        break;

      default:
        throw new NotImplementedException(env.info.getRequest().getDatabaseEngine().toString());
    }
  }

  private static TestEnvironment createGlobalDatabaseEnvironment(TestEnvironmentRequest request) {
    TestEnvironment env = new TestEnvironment(request);
    initRandomBase(env);
    initDatabaseParams(env);
    initAwsCredentials(env);
    initEnv(env);

    String globalClusterId = config.gdbGlobalClusterIdentifier;
    String secondaryRegion = config.gdbSecondaryRegion;

    if (StringUtils.isNullOrEmpty(secondaryRegion)) {
      throw new RuntimeException("GDB_SECONDARY_REGION environment variable is required for AURORA_GLOBAL deployment");
    }

    int port = getPort(request);
    env.info.setPrimaryRegion(env.info.getRegion());
    env.info.setSecondaryRegion(secondaryRegion);

    if (env.reuseDb) {
      // Reuse existing global database
      if (StringUtils.isNullOrEmpty(globalClusterId)) {
        throw new RuntimeException(
            "GDB_GLOBAL_CLUSTER_IDENTIFIER is required when REUSE_RDS_DB=true for AURORA_GLOBAL deployment");
      }
      if (!env.auroraUtil.doesGlobalClusterExist(globalClusterId)) {
        throw new RuntimeException(
            "Requested to reuse global cluster '" + globalClusterId + "' but it does not exist");
      }

      LOGGER.finer("Reusing existing global cluster: " + globalClusterId);
      env.info.setGlobalClusterIdentifier(globalClusterId);

      software.amazon.awssdk.services.rds.model.GlobalCluster gc = env.auroraUtil.describeGlobalCluster(globalClusterId);

      // Use the endpoint from the API response — do not construct it manually
      String globalEndpoint = gc.endpoint();
      env.info.setGlobalClusterEndpoint(globalEndpoint);

      // Find primary and secondary members
      for (software.amazon.awssdk.services.rds.model.GlobalClusterMember member : gc.globalClusterMembers()) {
        String clusterArn = member.dbClusterArn();
        if (member.isWriter()) {
          // Primary cluster — extract the cluster identifier from the ARN
          String primaryClusterId = clusterArn.substring(clusterArn.lastIndexOf(':') + 1);
          env.rdsDbName = primaryClusterId;
          env.info.setRdsDbName(primaryClusterId);
        } else {
          // Secondary cluster
          String secondaryClusterId = clusterArn.substring(clusterArn.lastIndexOf(':') + 1);
          env.info.setSecondaryClusterIdentifier(secondaryClusterId);
        }
      }

      // Get primary cluster info from RDS
      DBCluster primaryCluster = env.auroraUtil.getClusterInfo(env.rdsDbName);
      String primaryEndpoint = primaryCluster.endpoint();
      String primaryReaderEndpoint = primaryCluster.readerEndpoint();

      // Derive the instance domain suffix from the primary cluster endpoint, e.g.
      // "my-cluster.cluster-abc123.us-east-1.rds.amazonaws.com" -> "abc123.us-east-1.rds.amazonaws.com".
      String domainSuffix = primaryEndpoint.substring(primaryEndpoint.indexOf(".") + 1);
      // Strip the "cluster-" marker so the suffix matches instance endpoints (instance endpoints do
      // not carry the "cluster-" label). Without this the generated instance hosts are unresolvable.
      domainSuffix = domainSuffix.replaceFirst("^cluster-", "");
      env.rdsDbDomain = domainSuffix;

      env.info.setDatabaseEngine(primaryCluster.engine());
      env.info.setDatabaseEngineVersion(primaryCluster.engineVersion());

      // Set database info
      TestDatabaseInfo databaseInfo = env.info.getDatabaseInfo();
      databaseInfo.setClusterEndpoint(primaryEndpoint, port);
      databaseInfo.setClusterReadOnlyEndpoint(primaryReaderEndpoint, port);
      databaseInfo.setInstanceEndpointSuffix(domainSuffix, port);

      // Fetch live instances for the primary cluster
      List<TestInstanceInfo> instances = env.auroraUtil.getTestInstancesInfo(env.rdsDbName);
      databaseInfo.getInstances().clear();
      databaseInfo.getInstances().addAll(instances);

      // Set secondary cluster endpoint + populate secondary-region database info block
      String secondaryClusterId = env.info.getSecondaryClusterIdentifier();
      if (!StringUtils.isNullOrEmpty(secondaryClusterId)) {
        AwsCredentialsProvider credProvider = DefaultCredentialsProvider.create();
        RdsClient secondaryRds = RdsClient.builder()
            .region(Region.of(secondaryRegion))
            .credentialsProvider(credProvider)
            .build();
        try {
          DescribeDbClustersResponse resp = secondaryRds.describeDBClusters(
              DescribeDbClustersRequest.builder().dbClusterIdentifier(secondaryClusterId).build());
          if (resp.hasDbClusters() && !resp.dbClusters().isEmpty()) {
            env.info.setSecondaryClusterEndpoint(resp.dbClusters().get(0).endpoint());
          }
        } finally {
          secondaryRds.close();
        }
        populateSecondaryDatabaseInfo(env, secondaryClusterId, secondaryRegion, credProvider, port);
      }

      LOGGER.finer("Global cluster endpoint: " + obfuscateEndpoint(globalEndpoint));
      LOGGER.finer("Primary cluster endpoint: " + obfuscateEndpoint(primaryEndpoint));

    } else {
      // Create new global database
      LOGGER.finer("Creating new global database environment");

      // Create the primary Aurora cluster (reuses existing createDbCluster logic which
      // handles cluster creation, endpoint setup, instance creation, and waitForClusterAvailable)
      createDbCluster(env, request.getNumOfInstances());

      // Create global cluster with primary as source
      if (StringUtils.isNullOrEmpty(globalClusterId)) {
        globalClusterId = "gdb-" + env.info.getRandomBase();
      }
      env.info.setGlobalClusterIdentifier(globalClusterId);

      // Get the primary cluster ARN
      DBCluster primaryCluster = env.auroraUtil.getClusterInfo(env.rdsDbName);
      String primaryClusterArn = primaryCluster.dbClusterArn();

      env.auroraUtil.createGlobalCluster(globalClusterId,
          env.info.getDatabaseEngine(), env.info.getDatabaseEngineVersion(), primaryClusterArn);

      env.auroraUtil.waitUntilGlobalClusterAvailable(globalClusterId, 20);

      String secondaryClusterId = "gdb-secondary-" + env.info.getRandomBase();
      env.info.setSecondaryClusterIdentifier(secondaryClusterId);
      AwsCredentialsProvider credProvider = DefaultCredentialsProvider.create();

      String secondaryEndpoint = env.auroraUtil.createSecondaryCluster(
          secondaryClusterId, globalClusterId,
          env.info.getDatabaseEngine(), env.info.getDatabaseEngineVersion(),
          Region.of(secondaryRegion), credProvider, 2);
      env.info.setSecondaryClusterEndpoint(secondaryEndpoint);

      env.auroraUtil.waitUntilGlobalClusterAvailable(globalClusterId, 20);

      // Set global cluster endpoint from API response
      software.amazon.awssdk.services.rds.model.GlobalCluster gc = env.auroraUtil.describeGlobalCluster(globalClusterId);
      String globalEndpoint = gc.endpoint();
      env.info.setGlobalClusterEndpoint(globalEndpoint);

      LOGGER.finer("Global cluster endpoint: " + obfuscateEndpoint(globalEndpoint));

      // Populate the secondary-region database info block.
      populateSecondaryDatabaseInfo(env, secondaryClusterId, secondaryRegion, credProvider, port);
    }

    authorizeRunnerIpAddress(env);

    // Also authorize in the cluster's actual security group
    try {
      DBCluster clusterInfo = env.auroraUtil.getClusterInfo(env.rdsDbName);
      if (clusterInfo.vpcSecurityGroups() != null) {
        String runnerIP = env.auroraUtil.getPublicIPAddress();
        for (software.amazon.awssdk.services.rds.model.VpcSecurityGroupMembership sg : clusterInfo.vpcSecurityGroups()) {
          env.auroraUtil.ec2AuthorizeIPByGroupId(sg.vpcSecurityGroupId(), runnerIP);
        }
      }
    } catch (Exception ex) {
      LOGGER.warning("Failed to authorize IP in cluster security group: " + ex.getMessage());
    }

    // Authorize IP in secondary region for cross-region connectivity
    if (!StringUtils.isNullOrEmpty(secondaryRegion) && !StringUtils.isNullOrEmpty(env.info.getSecondaryClusterEndpoint())) {
      try {
        AuroraTestUtility secondaryUtil = new AuroraTestUtility(secondaryRegion, env.rdsEndpoint);
        String runnerIP = secondaryUtil.getPublicIPAddress();
        secondaryUtil.ec2AuthorizeIP(runnerIP);

        // Also authorize the secondary cluster's actual VPC security groups, mirroring
        // what we do for the primary cluster above. The secondary cluster can carry a
        // different SG membership than the one looked up by name, so authorizing only
        // the default SG by name may target the wrong group when multiple VPCs exist.
        String secondaryClusterId = env.info.getSecondaryClusterIdentifier();
        if (!StringUtils.isNullOrEmpty(secondaryClusterId)) {
          AwsCredentialsProvider credProvider = DefaultCredentialsProvider.create();
          RdsClient secondaryRds = RdsClient.builder()
              .region(Region.of(secondaryRegion))
              .credentialsProvider(credProvider)
              .build();
          try {
            DescribeDbClustersResponse resp = secondaryRds.describeDBClusters(
                DescribeDbClustersRequest.builder().dbClusterIdentifier(secondaryClusterId).build());
            if (resp.hasDbClusters() && !resp.dbClusters().isEmpty()) {
              DBCluster secondaryCluster = resp.dbClusters().get(0);
              if (secondaryCluster.vpcSecurityGroups() != null) {
                for (software.amazon.awssdk.services.rds.model.VpcSecurityGroupMembership sg
                    : secondaryCluster.vpcSecurityGroups()) {
                  secondaryUtil.ec2AuthorizeIPByGroupId(sg.vpcSecurityGroupId(), runnerIP);
                }
              }
            }
          } finally {
            secondaryRds.close();
          }
        }

        LOGGER.finer("Authorized runner IP in secondary region " + secondaryRegion);
      } catch (Exception ex) {
        LOGGER.warning("Failed to authorize IP in secondary region: " + ex.getMessage());
      }
      waitForConnectivity(env.info.getSecondaryClusterEndpoint(), port);
    }

    waitForConnectivity(env.info.getDatabaseInfo().getClusterEndpoint(), port);

    configureIamAccess(env);

    return env;
  }

  /**
   * Fetches the secondary-region cluster details and populates a {@link TestDatabaseInfo} block on
   * the environment info so the test container (Ruby side) can reach region-B instances directly and
   * proxy them. The secondary cluster lives in a different AWS region, so a region-scoped
   * {@link RdsClient} is used rather than the default (primary-region) client.
   *
   * @param env the test environment
   * @param secondaryClusterId the secondary cluster identifier
   * @param secondaryRegion the secondary AWS region id
   * @param credProvider AWS credentials provider
   * @param port the database port
   */
  private static void populateSecondaryDatabaseInfo(
      TestEnvironment env,
      String secondaryClusterId,
      String secondaryRegion,
      AwsCredentialsProvider credProvider,
      int port) {

    RdsClient secondaryRds = RdsClient.builder()
        .region(Region.of(secondaryRegion))
        .credentialsProvider(credProvider)
        .build();
    try {
      DescribeDbClustersResponse resp = secondaryRds.describeDBClusters(
          DescribeDbClustersRequest.builder().dbClusterIdentifier(secondaryClusterId).build());
      if (!resp.hasDbClusters() || resp.dbClusters().isEmpty()) {
        LOGGER.warning("Secondary cluster not found while populating secondary database info: " + secondaryClusterId);
        return;
      }

      DBCluster secondaryCluster = resp.dbClusters().get(0);
      String secondaryEndpoint = secondaryCluster.endpoint();
      String secondaryReaderEndpoint = secondaryCluster.readerEndpoint();

      // Derive the instance domain suffix from the secondary cluster endpoint, e.g.
      // "gdb-secondary-xyz.cluster-abc123.us-west-2.rds.amazonaws.com" ->
      // "abc123.us-west-2.rds.amazonaws.com".
      String secondaryDomainSuffix = null;
      if (!StringUtils.isNullOrEmpty(secondaryEndpoint)) {
        secondaryDomainSuffix = secondaryEndpoint.substring(secondaryEndpoint.indexOf(".") + 1);
        // Strip the "cluster-" marker so the suffix matches instance endpoints.
        secondaryDomainSuffix = secondaryDomainSuffix.replaceFirst("^cluster-", "");
      }

      TestDatabaseInfo secondaryInfo = new TestDatabaseInfo();
      secondaryInfo.setUsername(env.info.getDatabaseInfo().getUsername());
      secondaryInfo.setPassword(env.info.getDatabaseInfo().getPassword());
      secondaryInfo.setDefaultDbName(env.info.getDatabaseInfo().getDefaultDbName());
      if (!StringUtils.isNullOrEmpty(secondaryEndpoint)) {
        secondaryInfo.setClusterEndpoint(secondaryEndpoint, port);
      }
      if (!StringUtils.isNullOrEmpty(secondaryReaderEndpoint)) {
        secondaryInfo.setClusterReadOnlyEndpoint(secondaryReaderEndpoint, port);
      }
      if (!StringUtils.isNullOrEmpty(secondaryDomainSuffix)) {
        secondaryInfo.setInstanceEndpointSuffix(secondaryDomainSuffix, port);
      }

      // Fetch live instances for the secondary cluster using the region-scoped client.
      for (DBClusterMember member : secondaryCluster.dbClusterMembers()) {
        DescribeDbInstancesResponse instResp = secondaryRds.describeDBInstances(
            DescribeDbInstancesRequest.builder()
                .dbInstanceIdentifier(member.dbInstanceIdentifier())
                .build());
        if (instResp.hasDbInstances() && !instResp.dbInstances().isEmpty()) {
          DBInstance dbInstance = instResp.dbInstances().get(0);
          secondaryInfo.getInstances().add(
              new TestInstanceInfo(
                  dbInstance.dbInstanceIdentifier(),
                  dbInstance.endpoint().address(),
                  dbInstance.endpoint().port()));
        }
      }

      env.info.setSecondaryDatabaseInfo(secondaryInfo);
      LOGGER.finer("Populated secondary database info with " + secondaryInfo.getInstances().size()
          + " instances in region " + secondaryRegion);
    } catch (Exception ex) {
      LOGGER.warning("Failed to populate secondary database info: " + ex.getMessage());
    } finally {
      secondaryRds.close();
    }
  }

  private static void createDbCluster(TestEnvironment env) {

    switch (env.info.getRequest().getDatabaseInstances()) {
      case SINGLE_INSTANCE:
        initAwsCredentials(env);
        env.numOfInstances = 1;
        createDbCluster(env, 1);
        break;
      case MULTI_INSTANCE:
        initAwsCredentials(env);

        env.numOfInstances = env.info.getRequest().getNumOfInstances();
        if (env.info.getRequest().getDatabaseEngineDeployment() == DatabaseEngineDeployment.AURORA) {
          if (env.numOfInstances < 1 || env.numOfInstances > 15) {
            LOGGER.warning(
                env.numOfInstances + " instances were requested but the requested number must be "
                    + "between 1 and 15. 5 instances will be used as a default.");
            env.numOfInstances = 5;
          }
        }
        if (env.info.getRequest().getDatabaseEngineDeployment() == DatabaseEngineDeployment.RDS_MULTI_AZ_CLUSTER) {
          if (env.numOfInstances != 3) {
            LOGGER.warning(
                env.numOfInstances + " instances were requested but the requested number must be 3. "
                    + "3 instances will be used as a default.");
            env.numOfInstances = 3;
          }
        }

        createDbCluster(env, env.numOfInstances);
        break;
      default:
        throw new NotImplementedException(env.info.getRequest().getDatabaseEngine().toString());
    }
  }

  private static void createDbCluster(TestEnvironment env, int numOfInstances) {

    if (env.reuseDb) {
      if (StringUtils.isNullOrEmpty(env.rdsDbDomain)) {
        throw new RuntimeException("Environment variable RDS_DB_DOMAIN is required.");
      }
      if (StringUtils.isNullOrEmpty(env.rdsDbName)) {
        throw new RuntimeException("Environment variable RDS_DB_NAME is required.");
      }

      if (!env.auroraUtil.doesClusterExist(env.rdsDbName)) {
        throw new RuntimeException(
            "It's requested to reuse existing DB cluster but it doesn't exist: "
                + env.rdsDbName
                + ".cluster-"
                + env.rdsDbDomain);
      }
      LOGGER.finer(
          "Reuse existing cluster " + env.rdsDbName + ".cluster-" + env.rdsDbDomain);

      DBCluster clusterInfo = env.auroraUtil.getClusterInfo(env.rdsDbName);

      DatabaseEngine existingClusterDatabaseEngine = env.auroraUtil.getClusterEngine(clusterInfo);
      if (existingClusterDatabaseEngine != env.info.getRequest().getDatabaseEngine()) {
        throw new RuntimeException(
            "Existing cluster is "
                + existingClusterDatabaseEngine
                + " cluster. "
                + env.info.getRequest().getDatabaseEngine()
                + " is expected.");
      }

      env.info.setDatabaseEngine(clusterInfo.engine());
      env.info.setDatabaseEngineVersion(clusterInfo.engineVersion());
    } else {
      if (StringUtils.isNullOrEmpty(env.rdsDbName)) {
        int remainingTries = 5;
        boolean clusterExists = false;
        while (remainingTries-- > 0) {
          env.rdsDbName = getRandomName(env);
          if (env.auroraUtil.doesClusterExist(env.rdsDbName)) {
            clusterExists = true;
            env.info.setRandomBase(null);
            initRandomBase(env);
            LOGGER.finest("Cluster " + env.rdsDbName + " already exists. Pick up another name.");
          } else {
            clusterExists = false;
            LOGGER.finer("Cluster to create: " + env.rdsDbName);
            break;
          }
        }
        if (clusterExists) {
          throw new RuntimeException("Can't pick up a cluster name.");
        }
      } else {
        // A specific RDS_DB_NAME was provided. If the cluster already exists, fail without cleanup.
        if (env.auroraUtil.doesClusterExist(env.rdsDbName)) {
          throw new RuntimeException(
              "REUSE_RDS_DB is false but DB cluster '" + env.rdsDbName + "' already exists. "
                  + "Either set REUSE_RDS_DB=true to reuse the existing cluster, "
                  + "or remove/rename the existing cluster before running tests.");
        }
      }

      try {
        String engine = getDbEngine(env.info.getRequest());
        String engineVersion = getDbEngineVersion(engine, env);
        if (StringUtils.isNullOrEmpty(engineVersion)) {
          throw new RuntimeException("Failed to get engine version.");
        }
        String instanceClass = env.auroraUtil.getDbInstanceClass(env.info.getRequest());

        LOGGER.finer("Using " + engine + " " + engineVersion);

        // Pre-check cluster and instance quota before attempting creation
        env.auroraUtil.checkClusterQuota(numOfInstances);

        env.auroraUtil.createCluster(
            env.info.getDatabaseInfo().getUsername(),
            env.info.getDatabaseInfo().getPassword(),
            env.info.getDatabaseInfo().getDefaultDbName(),
            env.rdsDbName,
            env.info.getRequest().getDatabaseEngineDeployment(),
            env.info.getRegion(),
            engine,
            instanceClass,
            engineVersion,
            env.info.getClusterParameterGroupName(),
            numOfInstances);

        List<DBInstance> dbInstances = env.auroraUtil.getDBInstances(env.rdsDbName);
        if (dbInstances.isEmpty()) {
          throw new RuntimeException("Failed to get instance information for cluster " + env.rdsDbName);
        }

        final String instanceEndpoint = dbInstances.get(0).endpoint().address();
        env.rdsDbDomain = instanceEndpoint.substring(instanceEndpoint.indexOf(".") + 1);
        env.info.setDatabaseEngine(engine);
        env.info.setDatabaseEngineVersion(engineVersion);
        LOGGER.finer(
            "Created a new cluster " + env.rdsDbName + ".cluster-" + env.rdsDbDomain);
      } catch (Exception e) {

        LOGGER.finer("Error creating a cluster " + env.rdsDbName + ". " + e.getMessage());

        // remove cluster and instances
        LOGGER.finer("Deleting cluster " + env.rdsDbName);
        env.auroraUtil.deleteCluster(env.rdsDbName, env.info.getRequest().getDatabaseEngineDeployment(), false);
        LOGGER.finer("Deleted cluster " + env.rdsDbName);

        throw new RuntimeException(e);
      }
    }

    env.info.setRdsDbName(env.rdsDbName);

    int port = getPort(env.info.getRequest());

    env.info
        .getDatabaseInfo()
        .setClusterEndpoint(env.rdsDbName + ".cluster-" + env.rdsDbDomain, port);
    env.info
        .getDatabaseInfo()
        .setClusterReadOnlyEndpoint(
            env.rdsDbName + ".cluster-ro-" + env.rdsDbDomain, port);
    env.info.getDatabaseInfo().setInstanceEndpointSuffix(env.rdsDbDomain, port);

    List<TestInstanceInfo> instances = env.auroraUtil.getTestInstancesInfo(env.rdsDbName);
    env.info.getDatabaseInfo().getInstances().clear();
    env.info.getDatabaseInfo().getInstances().addAll(instances);

    // Make sure the cluster is available and accessible.
    try {
      env.auroraUtil.waitUntilClusterHasRightState(env.rdsDbName);
    } catch (InterruptedException ex) {
      Thread.currentThread().interrupt();
      throw new RuntimeException(ex);
    }

    // Create an 'rds_tools' extension for RDS PG
    final DatabaseEngineDeployment deployment = env.info.getRequest().getDatabaseEngineDeployment();
    final DatabaseEngine engine = env.info.getRequest().getDatabaseEngine();
    if ((DatabaseEngineDeployment.RDS_MULTI_AZ_CLUSTER.equals(deployment)
            || DatabaseEngineDeployment.RDS_MULTI_AZ_INSTANCE.equals(deployment))
        && DatabaseEngine.PG.equals(engine)) {
      DriverHelper.registerDriver(engine);

      try (Connection conn = DriverHelper.getDriverConnection(env.info);
          Statement stmt = conn.createStatement()) {
        stmt.execute("CREATE EXTENSION IF NOT EXISTS rds_tools");
      } catch (SQLException e) {
        throw new RuntimeException("An exception occurred while creating the rds_tools extension.", e);
      }
    }
  }

  private static void initEnv(TestEnvironment env) {
    env.info.setRegion(
        !StringUtils.isNullOrEmpty(config.rdsDbRegion)
            ? config.rdsDbRegion
            : DEFAULT_AWS_REGION);

    env.reuseDb = config.reuseRdsDb;
    env.rdsDbName = config.rdsDbName; // "cluster-mysql"
    env.rdsDbDomain = config.rdsDbDomain; // "XYZ.us-west-2.rds.amazonaws.com"
    env.rdsEndpoint = config.rdsEndpoint; // "XYZ.us-west-2.rds.amazonaws.com"
    env.info.setRdsEndpoint(env.rdsEndpoint);

    env.auroraUtil =
        new AuroraTestUtility(
            env.info.getRegion(),
            env.rdsEndpoint,
            env.awsAccessKeyId,
            env.awsSecretAccessKey,
            env.awsSessionToken);
  }

  private static void createMultiAzInstance(TestEnvironment env) {

    env.auroraUtil =
        new AuroraTestUtility(
            env.info.getRegion(),
            env.rdsEndpoint,
            env.awsAccessKeyId,
            env.awsSecretAccessKey,
            env.awsSessionToken);

    ArrayList<TestInstanceInfo> instances = new ArrayList<>();

    if (env.reuseDb) {
      if (StringUtils.isNullOrEmpty(env.rdsDbDomain)) {
        throw new RuntimeException("Environment variable RDS_DB_DOMAIN is required.");
      }
      if (StringUtils.isNullOrEmpty(env.rdsDbName)) {
        throw new RuntimeException("Environment variable RDS_DB_NAME is required.");
      }

      if (!env.auroraUtil.doesInstanceExist(env.rdsDbName)) {
        throw new RuntimeException(
            "It's requested to reuse existing RDS instance but it doesn't exist: "
                + env.rdsDbName
                + "."
                + env.rdsDbDomain);
      }
      LOGGER.finer(
          "Reuse existing RDS Instance " + env.rdsDbName + "." + env.rdsDbDomain);

      DBInstance instanceInfo = env.auroraUtil.getRdsInstanceInfo(env.rdsDbName);

      DatabaseEngine existingRdsInstanceDatabaseEngine = env.auroraUtil.getRdsInstanceEngine(instanceInfo);
      if (existingRdsInstanceDatabaseEngine != env.info.getRequest().getDatabaseEngine()) {
        throw new RuntimeException(
            "Existing RDS Instance is "
                + existingRdsInstanceDatabaseEngine
                + " instance. "
                + env.info.getRequest().getDatabaseEngine()
                + " is expected.");
      }

      env.info.setDatabaseEngine(instanceInfo.engine());
      env.info.setDatabaseEngineVersion(instanceInfo.engineVersion());
      instances.add(new TestInstanceInfo(
          instanceInfo.dbInstanceIdentifier(),
          instanceInfo.endpoint().address(),
          instanceInfo.endpoint().port()));

    } else {
      if (StringUtils.isNullOrEmpty(env.rdsDbName)) {
        env.rdsDbName = getRandomName(env);
        LOGGER.finer("RDS Instance to create: " + env.rdsDbName);
      } else {
        // A specific RDS_DB_NAME was provided. If the instance already exists, fail without cleanup.
        if (env.auroraUtil.doesInstanceExist(env.rdsDbName)) {
          throw new RuntimeException(
              "REUSE_RDS_DB is false but RDS instance '" + env.rdsDbName + "' already exists. "
                  + "Either set REUSE_RDS_DB=true to reuse the existing instance, "
                  + "or remove/rename the existing instance before running tests.");
        }
      }

      try {
        String engine = getDbEngine(env.info.getRequest());
        String engineVersion = getDbEngineVersion(engine, env);
        if (StringUtils.isNullOrEmpty(engineVersion)) {
          throw new RuntimeException("Failed to get engine version.");
        }
        String instanceClass = env.auroraUtil.getDbInstanceClass(env.info.getRequest());

        LOGGER.finer("Using " + engine + " " + engineVersion);

        env.rdsDbDomain =
            env.auroraUtil.createMultiAzInstance(
                env.info.getDatabaseInfo().getUsername(),
                env.info.getDatabaseInfo().getPassword(),
                env.info.getDatabaseInfo().getDefaultDbName(),
                env.rdsDbName,
                env.info.getRequest().getDatabaseEngineDeployment(),
                engine,
                instanceClass,
                engineVersion,
                instances);

        env.info.setDatabaseEngine(engine);
        env.info.setDatabaseEngineVersion(engineVersion);
        LOGGER.finer(
            "Created a new RDS Instance " + env.rdsDbName + "." + env.rdsDbDomain);
      } catch (Exception e) {

        LOGGER.finer("Error creating a RDS Instance " + env.rdsDbName + ". " + e);

        // remove RDS instance
        LOGGER.finer("Deleting RDS Instance " + env.rdsDbName);
        env.auroraUtil.deleteMultiAzInstance(env.rdsDbName, false);
        LOGGER.finer("Deleted RDS Instance " + env.rdsDbName);

        throw new RuntimeException(e);
      }
    }

    int port = getPort(env.info.getRequest());
    env.info.getDatabaseInfo().setInstanceEndpointSuffix(env.rdsDbDomain, port);

    env.info.getDatabaseInfo().getInstances().clear();
    env.info.getDatabaseInfo().getInstances().addAll(instances);

    final DatabaseEngineDeployment deployment = env.info.getRequest().getDatabaseEngineDeployment();
    final DatabaseEngine engine = env.info.getRequest().getDatabaseEngine();

    // Create 'rds_tools' extension for RDS Instance.
    if (DatabaseEngineDeployment.RDS_MULTI_AZ_INSTANCE.equals(deployment) && DatabaseEngine.PG.equals(engine)) {
      DriverHelper.registerDriver(engine);

      try (Connection conn = DriverHelper.getDriverConnection(env.info);
          Statement stmt = conn.createStatement()) {
        stmt.execute("CREATE EXTENSION IF NOT EXISTS rds_tools");
      } catch (SQLException e) {
        throw new RuntimeException("An exception occurred while creating the rds_tools extension.", e);
      }
    }
  }

  private static void authorizeIP(TestEnvironment env) {
    try {
      env.runnerIP = env.auroraUtil.getPublicIPAddress();
      LOGGER.finest("Test runner IP resolved.");
    } catch (UnknownHostException e) {
      throw new RuntimeException(e);
    }
    env.auroraUtil.ec2AuthorizeIP(env.runnerIP);
    LOGGER.finest(String.format("Test runner IP authorized. Usage count: %d",
        ipAddressUsageRefCount.get()));
  }

  private static void deAuthorizeIP(TestEnvironment env) {
    if (ipAddressUsageRefCount.decrementAndGet() == 0) {
      if (env.runnerIP == null) {
        try {
          env.runnerIP = env.auroraUtil.getPublicIPAddress();
        } catch (UnknownHostException e) {
          throw new RuntimeException(e);
        }
      }

      if (!env.reuseDb) {
        // TODO: TEMPORARY
        LOGGER.finest(String.format(
            "Test runner IP de-authorization skipped (temporarily disabled). Usage count: %d",
            ipAddressUsageRefCount.get()));
      } else {
        LOGGER.finest("The IP address usage count hit 0, but the REUSE_RDS_DB was set to true, so IP "
            + "de-authorization was skipped.");
      }
    } else {
      LOGGER.finest("IP usage count: " + ipAddressUsageRefCount.get());
    }
  }

  private static void initRandomBase(TestEnvironment env) {
    String randomBase = env.info.getRandomBase();
    if (StringUtils.isNullOrEmpty(randomBase)) {
      env.info.setRandomBase(generateRandom(10));
    }
  }

  private static String getRandomName(TestEnvironment env) {

    switch (env.info.getRequest().getDatabaseEngine()) {
      case MYSQL:
        return "test-mysql-" + env.info.getRandomBase();
      case PG:
        return "test-pg-" + env.info.getRandomBase();
      default:
        return env.info.getRandomBase();
    }
  }

  private static String generateRandom(int length) {
    String alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";

    int n = alphabet.length();
    StringBuilder result = new StringBuilder();
    Random r = new Random();

    for (int i = 0; i < length; i++) {
      result.append(alphabet.charAt(r.nextInt(n)));
    }

    return result.toString();
  }

  private static String getDbEngine(TestEnvironmentRequest request) {
    switch (request.getDatabaseEngineDeployment()) {
      case AURORA:
      case AURORA_GLOBAL:
        return getAuroraDbEngine(request);
      case RDS:
      case RDS_MULTI_AZ_CLUSTER:
      case RDS_MULTI_AZ_INSTANCE:
        return getRdsEngine(request);
      default:
        throw new NotImplementedException(request.getDatabaseEngineDeployment().toString());
    }
  }

  private static String getAuroraDbEngine(TestEnvironmentRequest request) {
    switch (request.getDatabaseEngine()) {
      case MYSQL:
        return "aurora-mysql";
      case PG:
        return "aurora-postgresql";
      default:
        throw new NotImplementedException(request.getDatabaseEngine().toString());
    }
  }

  private static String getRdsEngine(TestEnvironmentRequest request) {
    switch (request.getDatabaseEngine()) {
      case MYSQL:
        return "mysql";
      case PG:
        return "postgres";
      default:
        throw new NotImplementedException(request.getDatabaseEngine().toString());
    }
  }

  private static String getDbEngineVersion(String engineName, TestEnvironment env) {
    String systemPropertyVersion;
    TestEnvironmentRequest request = env.info.getRequest();
    switch (request.getDatabaseEngine()) {
      case MYSQL:
        systemPropertyVersion = config.mysqlVersion;
        break;
      case PG:
        systemPropertyVersion = config.pgVersion;
        break;
      default:
        throw new NotImplementedException(request.getDatabaseEngine().toString());
    }
    return findEngineVersion(env, engineName, systemPropertyVersion);
  }

  private static String findEngineVersion(
      TestEnvironment env,
      String engineName,
      String systemPropertyVersion) {

    if (StringUtils.isNullOrEmpty(systemPropertyVersion)) {
      return env.auroraUtil.getDefaultVersion(engineName);
    }
    switch (systemPropertyVersion.toLowerCase()) {
      case "default":
        return env.auroraUtil.getDefaultVersion(engineName);
      case "latest":
        return env.auroraUtil.getLatestVersion(engineName);
      default:
        return systemPropertyVersion;
    }
  }

  private static int getPort(TestEnvironmentRequest request) {
    switch (request.getDatabaseEngine()) {
      case MYSQL:
        return 3306;
      case PG:
        return 5432;
      default:
        throw new NotImplementedException(request.getDatabaseEngine().toString());
    }
  }

  private static void initDatabaseParams(TestEnvironment env) {
    final String dbName = (config.dbName == null
              ? "test_database"
              : config.dbName.trim());

    final String dbUsername = (!StringUtils.isNullOrEmpty(config.dbUsername)
              ? config.dbUsername
              : "test_user");
    final String dbPassword = (!StringUtils.isNullOrEmpty(config.dbPassword)
              ? config.dbPassword
              : "secret_password");

    env.info.setDatabaseInfo(new TestDatabaseInfo());
    env.info.setValkeyServerInfo(new TestDatabaseInfo());
    env.info.getDatabaseInfo().setUsername(dbUsername);
    env.info.getDatabaseInfo().setPassword(dbPassword);
    env.info.getDatabaseInfo().setDefaultDbName(dbName);
  }

  private static void initAwsCredentials(TestEnvironment env) {
    env.awsAccessKeyId = config.awsAccessKeyId;
    env.awsSecretAccessKey = config.awsSecretAccessKey;
    env.awsSessionToken = config.awsSessionToken;
    env.kmsKeyId = config.kmsKeyId;

    if (StringUtils.isNullOrEmpty(env.awsAccessKeyId)) {
      throw new RuntimeException("Environment variable AWS_ACCESS_KEY_ID is required.");
    }
    if (StringUtils.isNullOrEmpty(env.awsSecretAccessKey)) {
      throw new RuntimeException("Environment variable AWS_SECRET_ACCESS_KEY is required.");
    }

    if (env.info
        .getRequest()
        .getFeatures()
        .contains(TestEnvironmentFeatures.AWS_CREDENTIALS_ENABLED)) {
      env.info.setAwsAccessKeyId(env.awsAccessKeyId);
      env.info.setAwsSecretAccessKey(env.awsSecretAccessKey);
      if (!StringUtils.isNullOrEmpty(env.awsSessionToken)) {
        env.info.setAwsSessionToken(env.awsSessionToken);
      }
    }
  }

  private static void createProxyContainers(TestEnvironment env) throws IOException {
    ContainerHelper containerHelper = new ContainerHelper();

    int port = getPort(env.info.getRequest());

    env.info.setProxyDatabaseInfo(new TestProxyDatabaseInfo());
    env.info.getProxyDatabaseInfo().setControlPort(PROXY_CONTROL_PORT);
    env.info.getProxyDatabaseInfo().setUsername(env.info.getDatabaseInfo().getUsername());
    env.info.getProxyDatabaseInfo().setPassword(env.info.getDatabaseInfo().getPassword());
    env.info.getProxyDatabaseInfo().setDefaultDbName(env.info.getDatabaseInfo().getDefaultDbName());

    env.proxyContainers = new ArrayList<>();

    for (TestInstanceInfo instance : env.info.getDatabaseInfo().getInstances()) {
      ToxiproxyContainer container =
          containerHelper.createProxyContainer(env.network, instance, PROXIED_DOMAIN_NAME_SUFFIX);

      container.start();
      env.proxyContainers.add(container);
      final ToxiproxyClient toxiproxyClient = new ToxiproxyClient(
          container.getHost(),
          container.getMappedPort(PROXY_CONTROL_PORT));

      containerHelper.createProxy(
          toxiproxyClient,
          instance.getHost(),
          instance.getPort());
    }

    if (!StringUtils.isNullOrEmpty(env.info.getDatabaseInfo().getClusterEndpoint())) {
      env.proxyContainers.add(
          containerHelper.createAndStartProxyContainer(
              env.network,
              "proxy-cluster",
              env.info.getDatabaseInfo().getClusterEndpoint() + PROXIED_DOMAIN_NAME_SUFFIX,
              env.info.getDatabaseInfo().getClusterEndpoint(),
              port));

      env.info
          .getProxyDatabaseInfo()
          .setClusterEndpoint(
              env.info.getDatabaseInfo().getClusterEndpoint() + PROXIED_DOMAIN_NAME_SUFFIX,
              PROXY_PORT);
    }

    if (!StringUtils.isNullOrEmpty(env.info.getDatabaseInfo().getClusterReadOnlyEndpoint())) {
      env.proxyContainers.add(
          containerHelper.createAndStartProxyContainer(
              env.network,
              "proxy-ro-cluster",
              env.info.getDatabaseInfo().getClusterReadOnlyEndpoint() + PROXIED_DOMAIN_NAME_SUFFIX,
              env.info.getDatabaseInfo().getClusterReadOnlyEndpoint(),
              port));

      env.info
          .getProxyDatabaseInfo()
          .setClusterReadOnlyEndpoint(
              env.info.getDatabaseInfo().getClusterReadOnlyEndpoint() + PROXIED_DOMAIN_NAME_SUFFIX,
              PROXY_PORT);
    }

    if (!StringUtils.isNullOrEmpty(env.info.getDatabaseInfo().getInstanceEndpointSuffix())) {
      env.info
          .getProxyDatabaseInfo()
          .setInstanceEndpointSuffix(
              env.info.getDatabaseInfo().getInstanceEndpointSuffix() + PROXIED_DOMAIN_NAME_SUFFIX,
              PROXY_PORT);
    }

    for (TestInstanceInfo instanceInfo : env.info.getDatabaseInfo().getInstances()) {
      TestInstanceInfo proxyInstanceInfo =
          new TestInstanceInfo(
              instanceInfo.getInstanceId(),
              instanceInfo.getHost() + PROXIED_DOMAIN_NAME_SUFFIX,
              PROXY_PORT);
      env.info.getProxyDatabaseInfo().getInstances().add(proxyInstanceInfo);
    }

    // For AURORA_GLOBAL, also proxy the secondary-region instances and endpoints.
    if (env.info.getSecondaryDatabaseInfo() != null) {
      createSecondaryProxyContainers(env, containerHelper, port);
    }
  }

  /**
   * Stands up Toxiproxy containers for the secondary-region cluster (instances, cluster endpoint,
   * and reader endpoint) and records the proxied hosts + control port in a
   * {@link TestProxyDatabaseInfo} on the environment info. Mirrors the primary-region proxying in
   * {@link #createProxyContainers(TestEnvironment)}.
   *
   * @param env the test environment
   * @param containerHelper the container helper
   * @param port the database port
   */
  private static void createSecondaryProxyContainers(
      TestEnvironment env, ContainerHelper containerHelper, int port) throws IOException {

    TestDatabaseInfo secondaryInfo = env.info.getSecondaryDatabaseInfo();

    TestProxyDatabaseInfo secondaryProxyInfo = new TestProxyDatabaseInfo();
    secondaryProxyInfo.setControlPort(PROXY_CONTROL_PORT);
    secondaryProxyInfo.setUsername(secondaryInfo.getUsername());
    secondaryProxyInfo.setPassword(secondaryInfo.getPassword());
    secondaryProxyInfo.setDefaultDbName(secondaryInfo.getDefaultDbName());
    env.info.setSecondaryProxyDatabaseInfo(secondaryProxyInfo);

    for (TestInstanceInfo instance : secondaryInfo.getInstances()) {
      ToxiproxyContainer container =
          containerHelper.createProxyContainer(env.network, instance, PROXIED_DOMAIN_NAME_SUFFIX);

      container.start();
      env.proxyContainers.add(container);
      final ToxiproxyClient toxiproxyClient = new ToxiproxyClient(
          container.getHost(),
          container.getMappedPort(PROXY_CONTROL_PORT));

      containerHelper.createProxy(
          toxiproxyClient,
          instance.getHost(),
          instance.getPort());
    }

    if (!StringUtils.isNullOrEmpty(secondaryInfo.getClusterEndpoint())) {
      env.proxyContainers.add(
          containerHelper.createAndStartProxyContainer(
              env.network,
              "proxy-secondary-cluster",
              secondaryInfo.getClusterEndpoint() + PROXIED_DOMAIN_NAME_SUFFIX,
              secondaryInfo.getClusterEndpoint(),
              port));

      secondaryProxyInfo.setClusterEndpoint(
          secondaryInfo.getClusterEndpoint() + PROXIED_DOMAIN_NAME_SUFFIX, PROXY_PORT);
    }

    if (!StringUtils.isNullOrEmpty(secondaryInfo.getClusterReadOnlyEndpoint())) {
      env.proxyContainers.add(
          containerHelper.createAndStartProxyContainer(
              env.network,
              "proxy-secondary-ro-cluster",
              secondaryInfo.getClusterReadOnlyEndpoint() + PROXIED_DOMAIN_NAME_SUFFIX,
              secondaryInfo.getClusterReadOnlyEndpoint(),
              port));

      secondaryProxyInfo.setClusterReadOnlyEndpoint(
          secondaryInfo.getClusterReadOnlyEndpoint() + PROXIED_DOMAIN_NAME_SUFFIX, PROXY_PORT);
    }

    if (!StringUtils.isNullOrEmpty(secondaryInfo.getInstanceEndpointSuffix())) {
      secondaryProxyInfo.setInstanceEndpointSuffix(
          secondaryInfo.getInstanceEndpointSuffix() + PROXIED_DOMAIN_NAME_SUFFIX, PROXY_PORT);
    }

    for (TestInstanceInfo instanceInfo : secondaryInfo.getInstances()) {
      TestInstanceInfo proxyInstanceInfo =
          new TestInstanceInfo(
              instanceInfo.getInstanceId(),
              instanceInfo.getHost() + PROXIED_DOMAIN_NAME_SUFFIX,
              PROXY_PORT);
      secondaryProxyInfo.getInstances().add(proxyInstanceInfo);
    }
  }

  private static void createTestContainer(TestEnvironment env) {
    final ContainerHelper containerHelper = new ContainerHelper();


    env.testContainer = containerHelper.createTestContainer(
        "aws/rds-test-container",
        ContainerImages.rubyBase(env.info.getRequest().getTargetRubyVersion()));

    TestEnvironmentConfiguration config = new TestEnvironmentConfiguration();

    env.testContainer
        .withNetworkAliases(TEST_CONTAINER_NAME)
        .withNetwork(env.network)
        .withEnv("TEST_ENV_INFO_JSON", getEnvironmentInfoAsString(env))
        .withEnv("TEST_ENV_DESCRIPTION", env.info.getRequest().getDisplayName())
        .withEnv("TEST_BG_ONLY", String.valueOf(config.testBlueGreenOnly))
        .withEnv("EXCLUDE_BG", String.valueOf(config.noBlueGreen))
        .withEnv("RUN_ENCRYPTION_ONLY", String.valueOf(config.testEncryptionOnly));

    if (env.info
        .getRequest()
        .getFeatures()
        .contains(TestEnvironmentFeatures.AWS_CREDENTIALS_ENABLED)) {
      env.testContainer
          .withEnv("AWS_ACCESS_KEY_ID", env.awsAccessKeyId)
          .withEnv("AWS_SECRET_ACCESS_KEY", env.awsSecretAccessKey)
          .withEnv("AWS_SESSION_TOKEN", env.awsSessionToken)
          .withEnv("AWS_REGION", env.info.getRegion())
          .withEnv("KMS_KEY_ID", env.kmsKeyId);
    }

    env.testContainer.start();
  }

  private static void createTelemetryXRayContainer(TestEnvironment env) {
    String xrayAwsRegion =
        !StringUtils.isNullOrEmpty(System.getenv("XRAY_AWS_REGION"))
            ? System.getenv("XRAY_AWS_REGION")
            : DEFAULT_AWS_REGION;

    LOGGER.finest("Creating XRay telemetry container");
    final ContainerHelper containerHelper = new ContainerHelper();

    env.telemetryXRayContainer = containerHelper.createTelemetryXrayContainer(
        xrayAwsRegion,
        env.network,
        TELEMETRY_XRAY_CONTAINER_NAME);

    if (!env.info
        .getRequest()
        .getFeatures()
        .contains(TestEnvironmentFeatures.AWS_CREDENTIALS_ENABLED)) {
      throw new RuntimeException("AWS_CREDENTIALS_ENABLED is required for XRay telemetry.");
    }

    env.telemetryXRayContainer
        .withEnv("AWS_ACCESS_KEY_ID", env.awsAccessKeyId)
        .withEnv("AWS_SECRET_ACCESS_KEY", env.awsSecretAccessKey)
        .withEnv("AWS_SESSION_TOKEN", env.awsSessionToken);

    env.info.setTracesTelemetryInfo(new TestTelemetryInfo(TELEMETRY_XRAY_CONTAINER_NAME, 2000));
    LOGGER.finest("Starting XRay telemetry container");
    env.telemetryXRayContainer.start();
  }

  private static void createTelemetryOtlpContainer(TestEnvironment env) {

    LOGGER.finest("Creating OTLP telemetry container");
    final ContainerHelper containerHelper = new ContainerHelper();

    env.telemetryOtlpContainer = containerHelper.createTelemetryOtlpContainer(
        env.network,
        TELEMETRY_OTLP_CONTAINER_NAME);

    if (!env.info
        .getRequest()
        .getFeatures()
        .contains(TestEnvironmentFeatures.AWS_CREDENTIALS_ENABLED)) {
      throw new RuntimeException("AWS_CREDENTIALS_ENABLED is required for OTLP telemetry.");
    }

    String otlpRegion = !StringUtils.isNullOrEmpty(System.getenv("OTLP_AWS_REGION"))
        ? System.getenv("OTLP_AWS_REGION")
        : DEFAULT_AWS_REGION;

    env.telemetryOtlpContainer
        .withEnv("AWS_ACCESS_KEY_ID", env.awsAccessKeyId)
        .withEnv("AWS_SECRET_ACCESS_KEY", env.awsSecretAccessKey)
        .withEnv("AWS_SESSION_TOKEN", env.awsSessionToken)
        .withEnv("AWS_REGION", otlpRegion);

    // The collector's OTLP/HTTP receiver: Ruby's OTLP exporters send traces and metrics over HTTP.
    if (USE_OTLP_CONTAINER_FOR_TRACES) {
      env.info.setTracesTelemetryInfo(new TestTelemetryInfo(TELEMETRY_OTLP_CONTAINER_NAME, 4318));
    }
    env.info.setMetricsTelemetryInfo(new TestTelemetryInfo(TELEMETRY_OTLP_CONTAINER_NAME, 4318));

    LOGGER.finest("Starting OTLP telemetry container");
    env.telemetryOtlpContainer.start();
  }

  private static void waitForConnectivity(String host, int port) {
    final int maxAttempts = 10;
    final int delaySeconds = 15;
    for (int attempt = 1; attempt <= maxAttempts; attempt++) {
      try (java.net.Socket socket = new java.net.Socket()) {
        socket.connect(new java.net.InetSocketAddress(host, port), 5000);
        LOGGER.finest(String.format("TCP connection to %s:%d succeeded on attempt %d", host, port, attempt));
        return;
      } catch (IOException e) {
        LOGGER.finest(String.format("TCP connection to %s:%d failed (attempt %d/%d), retrying in %ds...",
            host, port, attempt, maxAttempts, delaySeconds));
        try {
          Thread.sleep(delaySeconds * 1000L);
        } catch (InterruptedException ie) {
          Thread.currentThread().interrupt();
          throw new RuntimeException(ie);
        }
      }
    }
    throw new RuntimeException(String.format("Could not connect to %s:%d after %d attempts", host, port, maxAttempts));
  }

  private static void configureIamAccess(TestEnvironment env) {

    if (!env.info.getRequest().getFeatures().contains(TestEnvironmentFeatures.IAM)) {
      return;
    }

    final DatabaseEngineDeployment deployment = env.info.getRequest().getDatabaseEngineDeployment();

    env.info.setIamUsername(
        !StringUtils.isNullOrEmpty(config.iamUser)
            ? config.iamUser
            : "jane_doe");

    if (!env.reuseDb) {
      try {
        Class.forName(DriverHelper.getDriverClassname(env.info.getRequest().getDatabaseEngine()));
      } catch (ClassNotFoundException e) {
        throw new RuntimeException(
            "Driver not found: "
                + DriverHelper.getDriverClassname(env.info.getRequest().getDatabaseEngine()),
            e);
      }

      final String connectivityHost;
      final int connectivityPort;
      switch (deployment) {
        case AURORA:
        case AURORA_GLOBAL:
        case RDS_MULTI_AZ_CLUSTER:
          connectivityHost = env.info.getDatabaseInfo().getClusterEndpoint();
          connectivityPort = env.info.getDatabaseInfo().getClusterEndpointPort();
          break;
        case RDS_MULTI_AZ_INSTANCE:
          connectivityHost = env.info.getDatabaseInfo().getInstances().get(0).getHost();
          connectivityPort = env.info.getDatabaseInfo().getInstances().get(0).getPort();
          break;
        default:
          throw new UnsupportedOperationException(deployment.toString());
      }

      final String url = String.format(
          "%s%s:%d/%s",
          DriverHelper.getDriverProtocol(env.info.getRequest().getDatabaseEngine()),
          connectivityHost,
          connectivityPort,
          env.info.getDatabaseInfo().getDefaultDbName());

      try {
        waitForConnectivity(connectivityHost, connectivityPort);
        final boolean useRdsTools = env.info.getRequest().getFeatures()
              .contains(TestEnvironmentFeatures.BLUE_GREEN_DEPLOYMENT)
            && env.info.getRequest().getDatabaseEngine() == DatabaseEngine.PG
            && env.info.getRequest().getDatabaseEngineDeployment() == DatabaseEngineDeployment.RDS_MULTI_AZ_INSTANCE;
        env.auroraUtil.addAuroraAwsIamUser(
            env.info.getRequest().getDatabaseEngine(),
            url,
            env.info.getDatabaseInfo().getUsername(),
            env.info.getDatabaseInfo().getPassword(),
            env.info.getIamUsername(),
            env.info.getDatabaseInfo().getDefaultDbName(),
            useRdsTools);

      } catch (SQLException e) {
        throw new RuntimeException("Error configuring IAM access.", e);
      }
    }
  }

  private static String getEnvironmentInfoAsString(TestEnvironment env) {
    try {
      final ObjectMapper mapper = new ObjectMapper();
      return mapper.writeValueAsString(env.info);
    } catch (JsonProcessingException e) {
      throw new RuntimeException("Error serializing environment details.", e);
    }
  }

  public void runTests(String taskName) throws IOException, InterruptedException {
    final ContainerHelper containerHelper = new ContainerHelper();

    TestEnvironmentConfiguration config = new TestEnvironmentConfiguration();
    containerHelper.runTest(
        this.testContainer,
        taskName,
        config.includeTags,
        config.excludeTags,
        this.info.getRequest().getTargetRubyVersion());
  }

  public void debugTests(String taskName) throws IOException, InterruptedException {
    final ContainerHelper containerHelper = new ContainerHelper();

    TestEnvironmentConfiguration config = new TestEnvironmentConfiguration();
    containerHelper.debugTest(
        this.testContainer,
        taskName,
        config.includeTags,
        config.excludeTags,
        this.info.getRequest().getTargetRubyVersion());
  }

  @Override
  public void close() throws Exception {
    Exception firstException = null;

    for (GenericContainer<?> container : this.databaseContainers) {
      try {
        container.stop();
      } catch (Exception ex) {
        // ignore
      }
    }
    this.databaseContainers.clear();

    for (GenericContainer<?> container : this.valkeyContainers) {
      try {
        container.stop();
      } catch (Exception ex) {
        // ignore
      }
    }
    this.valkeyContainers.clear();

    if (this.telemetryXRayContainer != null) {
      try {
        this.telemetryXRayContainer.stop();
      } catch (Exception ex) {
        if (firstException == null) firstException = ex;
      }
      this.telemetryXRayContainer = null;
    }

    if (this.telemetryOtlpContainer != null) {
      try {
        this.telemetryOtlpContainer.stop();
      } catch (Exception ex) {
        if (firstException == null) firstException = ex;
      }
      this.telemetryOtlpContainer = null;
    }

    if (this.testContainer != null) {
      try {
        this.testContainer.stop();
      } catch (Exception ex) {
        if (firstException == null) firstException = ex;
      }
      this.testContainer = null;
    }

    if (this.proxyContainers != null) {
      for (ToxiproxyContainer proxyContainer : this.proxyContainers) {
        try {
          proxyContainer.stop();
        } catch (Exception ex) {
          if (firstException == null) firstException = ex;
        }
      }
      this.proxyContainers = null;
    }

    switch (this.info.getRequest().getDatabaseEngineDeployment()) {
      case AURORA:
        if (this.info.getRequest().getFeatures().contains(TestEnvironmentFeatures.BLUE_GREEN_DEPLOYMENT)
            && !StringUtils.isNullOrEmpty(this.info.getBlueGreenDeploymentId())) {
          try {
            deleteBlueGreenDeployment();
          } catch (Exception ex) {
            if (firstException == null) firstException = ex;
          }
          try {
            deleteDbCluster(true);
          } catch (Exception ex) {
            if (firstException == null) firstException = ex;
          }
          deleteCustomClusterParameterGroup(this.info.getClusterParameterGroupName());
        } else {
          boolean hasParamGroup = !StringUtils.isNullOrEmpty(this.info.getClusterParameterGroupName());
          try {
            deleteDbCluster(hasParamGroup);
          } catch (Exception ex) {
            if (firstException == null) firstException = ex;
          }
          if (hasParamGroup) {
            deleteCustomClusterParameterGroup(this.info.getClusterParameterGroupName());
          }
        }
        if (this.info.getRequest().getFeatures().contains(TestEnvironmentFeatures.AWS_CREDENTIALS_ENABLED)) {
          this.auroraUtil.testClusterParameterGroupsCleanUp();
        }
        deAuthorizeIP(this);
        break;
      case RDS_MULTI_AZ_CLUSTER:
        try {
          deleteDbCluster(false);
        } catch (Exception ex) {
          if (firstException == null) firstException = ex;
        }
        deAuthorizeIP(this);
        break;
      case RDS_MULTI_AZ_INSTANCE:
        if (this.info.getRequest().getFeatures().contains(TestEnvironmentFeatures.BLUE_GREEN_DEPLOYMENT)
            && !StringUtils.isNullOrEmpty(this.info.getBlueGreenDeploymentId())) {
          try {
            deleteBlueGreenDeployment();
          } catch (Exception ex) {
            if (firstException == null) firstException = ex;
          }
        }
        try {
          deleteMultiAzInstance();
        } catch (Exception ex) {
          if (firstException == null) firstException = ex;
        }
        deAuthorizeIP(this);
        break;
      case RDS:
        // not in use at the moment
        break;
      case DOCKER:
        // no external resources to dispose
        // do nothing
        break;
      case AURORA_GLOBAL:
        if (!this.reuseDb) {
          // Remove secondary cluster from global cluster, delete it
          String secondaryClusterId = this.info.getSecondaryClusterIdentifier();
          String globalClusterId = this.info.getGlobalClusterIdentifier();
          String secondaryRegion = this.info.getSecondaryRegion();
          if (!StringUtils.isNullOrEmpty(secondaryClusterId) && !StringUtils.isNullOrEmpty(globalClusterId)) {
            try {
              // Get secondary cluster ARN and remove from global cluster
              AwsCredentialsProvider credProvider = DefaultCredentialsProvider.create();
              RdsClient secRds = RdsClient.builder().region(Region.of(secondaryRegion)).credentialsProvider(credProvider).build();
              try {
                DescribeDbClustersResponse secDesc = secRds.describeDBClusters(
                    DescribeDbClustersRequest.builder().dbClusterIdentifier(secondaryClusterId).build());
                if (secDesc.hasDbClusters() && !secDesc.dbClusters().isEmpty()) {
                  String secArn = secDesc.dbClusters().get(0).dbClusterArn();
                  this.auroraUtil.removeClusterFromGlobalCluster(globalClusterId, secArn);
                  // Wait for removal to propagate by polling global cluster status
                  this.auroraUtil.waitUntilGlobalClusterAvailable(globalClusterId, 10);
                }
              } finally {
                secRds.close();
              }
              // Delete secondary cluster and wait for it to be fully gone
              this.auroraUtil.deleteSecondaryCluster(secondaryClusterId, Region.of(secondaryRegion), credProvider);
            } catch (Exception ex) {
              LOGGER.warning("Failed to clean up secondary cluster: " + ex.getMessage());
              if (firstException == null) firstException = ex;
            }
          }
          // Remove primary from global cluster
          if (!StringUtils.isNullOrEmpty(globalClusterId) && !StringUtils.isNullOrEmpty(this.rdsDbName)) {
            try {
              DBCluster primaryCluster = this.auroraUtil.getClusterInfo(this.rdsDbName);
              if (primaryCluster != null) {
                String primaryArn = primaryCluster.dbClusterArn();
                this.auroraUtil.removeClusterFromGlobalCluster(globalClusterId, primaryArn);
                // Wait for global cluster to reflect the removal
                this.auroraUtil.waitUntilGlobalClusterAvailable(globalClusterId, 10);
              }
            } catch (Exception ex) {
              LOGGER.warning("Failed to remove primary from global cluster: " + ex.getMessage());
            }
          }
          // Delete global cluster
          if (!StringUtils.isNullOrEmpty(globalClusterId)) {
            this.auroraUtil.deleteGlobalCluster(globalClusterId);
          }
          // Delete primary cluster
          try {
            deleteDbCluster(false);
          } catch (Exception ex) {
            if (firstException == null) firstException = ex;
          }
        }
        // De-authorize IP in secondary region
        String secondaryRegionCleanup = this.info.getSecondaryRegion();
        if (!StringUtils.isNullOrEmpty(secondaryRegionCleanup)) {
          try {
            AuroraTestUtility secondaryUtil = new AuroraTestUtility(secondaryRegionCleanup, null);
            String runnerIP = secondaryUtil.getPublicIPAddress();
            // TODO: TEMPORARY - see deAuthorizeIP. Not even refcount-guarded, so the first GDB leg
            // to finish revoked the secondary-region ingress the other leg was still using.
            // secondaryUtil.ec2DeauthorizesIP(runnerIP);
            LOGGER.finer("De-authorization skipped (temporarily disabled) in secondary region "
                + secondaryRegionCleanup);
          } catch (Exception ex) {
            LOGGER.warning("Failed to de-authorize IP in secondary region: " + ex.getMessage());
          }
        }
        deAuthorizeIP(this);
        break;
      default:
        throw new NotImplementedException(this.info.getRequest().getDatabaseEngineDeployment().toString());
    }

    if (firstException != null) {
      throw firstException;
    }
  }

  private void deleteDbCluster(boolean waitForCompletion) {
    if (!this.reuseDb) {
      LOGGER.finest("Deleting cluster " + obfuscateEndpoint(this.rdsDbName + ".cluster-" + this.rdsDbDomain));
      auroraUtil.deleteCluster(
          this.rdsDbName, this.info.getRequest().getDatabaseEngineDeployment(), waitForCompletion);
      LOGGER.finest("Deleted cluster " + obfuscateEndpoint(this.rdsDbName + ".cluster-" + this.rdsDbDomain));
    }
  }

  private void deleteMultiAzInstance() {
    if (!this.reuseDb) {
      LOGGER.finest("Deleting MultiAz Instance " + obfuscateEndpoint(this.rdsDbName + "." + this.rdsDbDomain));
      auroraUtil.deleteMultiAzInstance(this.rdsDbName, false);
      LOGGER.finest("Deleted MultiAz Instance " + obfuscateEndpoint(this.rdsDbName + "." + this.rdsDbDomain));
    }
  }

  private void deleteBlueGreenDeployment() throws InterruptedException {

    BlueGreenDeployment blueGreenDeployment;

    switch (this.info.getRequest().getDatabaseEngineDeployment()) {
      case AURORA:
        if (this.reuseDb) {
          break;
        }

        blueGreenDeployment = auroraUtil.getBlueGreenDeployment(this.info.getBlueGreenDeploymentId());

        if (blueGreenDeployment == null) {
          return;
        }

        // Wait for the switchover to fully settle, then re-fetch the deployment so that
        // status(), source() and target() reflect the final state. Without this re-fetch the
        // snapshot above can be captured mid-switchover (e.g. SWITCHOVER_IN_PROGRESS), which
        // sends teardown down the wrong branch and leaves the old cluster/instance orphaned.
        auroraUtil.waitUntilBlueGreenDeploymentHasRightState(
            this.info.getBlueGreenDeploymentId(), "available", "switchover_completed");
        blueGreenDeployment = auroraUtil.getBlueGreenDeployment(this.info.getBlueGreenDeploymentId());

        if (blueGreenDeployment == null) {
          return;
        }

        auroraUtil.deleteBlueGreenDeployment(this.info.getBlueGreenDeploymentId(), true);

        // Remove extra DB cluster

        // For BGD in AVAILABLE status: source = blue, target = green
        // For BGD in SWITCHOVER_COMPLETED: source = old1, target = blue
        LOGGER.finest("BG source: " + blueGreenDeployment.source());
        LOGGER.finest("BG target: " + blueGreenDeployment.target());

        if ("SWITCHOVER_COMPLETED".equals(blueGreenDeployment.status())) {
          // Delete old1 cluster
          DBCluster old1ClusterInfo = auroraUtil.getClusterByArn(blueGreenDeployment.source());
          if (old1ClusterInfo != null) {
            auroraUtil.waitUntilClusterHasRightState(old1ClusterInfo.dbClusterIdentifier(), "available");
            LOGGER.finest("Deleting Aurora cluster " + old1ClusterInfo.dbClusterIdentifier());
            auroraUtil.deleteCluster(
                old1ClusterInfo.dbClusterIdentifier(),
                this.info.getRequest().getDatabaseEngineDeployment(),
                true);
            LOGGER.finest("Deleted Aurora cluster " + old1ClusterInfo.dbClusterIdentifier());
          }
        } else {
          // Delete green cluster
          DBCluster greenClusterInfo = auroraUtil.getClusterByArn(blueGreenDeployment.target());
          if (greenClusterInfo != null) {
            auroraUtil.promoteClusterToStandalone(blueGreenDeployment.target());
            LOGGER.finest("Deleting Aurora cluster " + greenClusterInfo.dbClusterIdentifier());
            auroraUtil.deleteCluster(
                greenClusterInfo.dbClusterIdentifier(),
                this.info.getRequest().getDatabaseEngineDeployment(),
                true);
            LOGGER.finest("Deleted Aurora cluster " + greenClusterInfo.dbClusterIdentifier());
          }
        }
        break;
      case RDS_MULTI_AZ_INSTANCE:
        if (this.reuseDb) {
          break;
        }

        blueGreenDeployment = auroraUtil.getBlueGreenDeployment(this.info.getBlueGreenDeploymentId());

        if (blueGreenDeployment == null) {
          return;
        }

        // Wait for the switchover to fully settle, then re-fetch the deployment so that
        // status(), source() and target() reflect the final state. Without this re-fetch the
        // snapshot above can be captured mid-switchover (e.g. SWITCHOVER_IN_PROGRESS), which
        // sends teardown down the wrong branch and leaves the old cluster/instance orphaned.
        auroraUtil.waitUntilBlueGreenDeploymentHasRightState(
            this.info.getBlueGreenDeploymentId(), "available", "switchover_completed");
        blueGreenDeployment = auroraUtil.getBlueGreenDeployment(this.info.getBlueGreenDeploymentId());

        if (blueGreenDeployment == null) {
          return;
        }

        auroraUtil.deleteBlueGreenDeployment(this.info.getBlueGreenDeploymentId(), true);

        // For BGD in AVAILABLE status: source = blue, target = green
        // For BGD in SWITCHOVER_COMPLETED: source = old1, target = blue
        LOGGER.finest("BG source: " + blueGreenDeployment.source());
        LOGGER.finest("BG target: " + blueGreenDeployment.target());

        if ("SWITCHOVER_COMPLETED".equals(blueGreenDeployment.status())) {
          // Delete old1 cluster
          DBInstance old1InstanceInfo = auroraUtil.getRdsInstanceInfoByArn(blueGreenDeployment.source());
          if (old1InstanceInfo != null) {
            LOGGER.finest("Deleting MultiAz Instance " + old1InstanceInfo.dbInstanceIdentifier());
            auroraUtil.deleteMultiAzInstance(old1InstanceInfo.dbInstanceIdentifier(), true);
            LOGGER.finest("Deleted MultiAz Instance " + old1InstanceInfo.dbInstanceIdentifier());
          }
        } else {
          // Delete green cluster
          DBInstance greenInstanceInfo = auroraUtil.getRdsInstanceInfoByArn(blueGreenDeployment.target());
          if (greenInstanceInfo != null) {
            auroraUtil.promoteInstanceToStandalone(blueGreenDeployment.target());
            LOGGER.finest("Deleting MultiAz Instance " + greenInstanceInfo.dbInstanceIdentifier());
            auroraUtil.deleteMultiAzInstance(greenInstanceInfo.dbInstanceIdentifier(), true);
            LOGGER.finest("Deleted MultiAz Instance " + greenInstanceInfo.dbInstanceIdentifier());
          }
        }
        break;
      default:
        throw new RuntimeException("Unsupported " + this.info.getRequest().getDatabaseEngineDeployment());
    }
  }

  private void deleteCustomClusterParameterGroup(String groupName) {
    if (!this.reuseDb) {
      try {
        this.auroraUtil.deleteCustomClusterParameterGroup(groupName);
      } catch (Exception ex) {
        LOGGER.finest(String.format("Error deleting cluster parameter group %s. %s", groupName, ex));
      }
    }
  }

  private static void preCreateEnvironment(int currentEnvIndex) {
    int index = currentEnvIndex + 1; // inclusive
    int endIndex = index + NUM_OR_ENV_PRE_CREATE; //  exclusive
    if (endIndex > TestEnvironmentProvider.preCreateInfos.size()) {
      endIndex = TestEnvironmentProvider.preCreateInfos.size();
    }

    while (index < endIndex) {
      EnvPreCreateInfo preCreateInfo = TestEnvironmentProvider.preCreateInfos.get(index);

      if (preCreateInfo.envPreCreateFuture == null
          && (preCreateInfo.request.getDatabaseEngineDeployment() == DatabaseEngineDeployment.AURORA
            || preCreateInfo.request.getDatabaseEngineDeployment() == DatabaseEngineDeployment.RDS
            || preCreateInfo.request.getDatabaseEngineDeployment() == DatabaseEngineDeployment.RDS_MULTI_AZ_CLUSTER)) {

        // run environment creation in advance
        int finalIndex = index;
        LOGGER.finest(() -> String.format("Pre-create environment for [%d] - %s",
            finalIndex, preCreateInfo.request.getDisplayName()));

        final TestEnvironment env = new TestEnvironment(preCreateInfo.request);

        preCreateInfo.envPreCreateFuture = envPreCreateExecutor.submit(() -> {
          final long startTime = System.nanoTime();
          try {
            initRandomBase(env);
            initDatabaseParams(env);
            initAwsCredentials(env);

            switch (env.info.getRequest().getDatabaseEngineDeployment()) {
              case RDS_MULTI_AZ_INSTANCE:
                initEnv(env);
                cleanUp(env);
                authorizeRunnerIpAddress(env);
                createMultiAzInstance(env);
                configureIamAccess(env);
                break;
              case RDS_MULTI_AZ_CLUSTER:
                initEnv(env);
                cleanUp(env);
                authorizeRunnerIpAddress(env);
                createDbCluster(env);
                configureIamAccess(env);
                break;
              case AURORA:
                initEnv(env);
                cleanUp(env);
                authorizeRunnerIpAddress(env);

                if (env.info.getRequest().getFeatures().contains(TestEnvironmentFeatures.BLUE_GREEN_DEPLOYMENT)) {
                  createCustomClusterParameterGroup(env);
                }
                if (env.info.getClusterParameterGroupName() == null
                    && env.info.getRequest().getDatabaseEngine() == DatabaseEngine.MYSQL) {
                  createMysqlClusterParameterGroup(env);
                }
                createDbCluster(env);
                configureIamAccess(env);
                break;
              default:
                throw new NotImplementedException(env.info.getRequest().getDatabaseEngineDeployment().toString());
            }
            return env;

          } catch (Exception ex) {
            return ex;
          } finally {
            final long duration = TimeUnit.NANOSECONDS.toSeconds(System.nanoTime() - startTime);
            LOGGER.finest(() -> String.format(
                "Pre-create environment task [%d] run in background for %d sec.",
                finalIndex,
                duration));
          }
        });

      }
      index++;
    }
  }
}
