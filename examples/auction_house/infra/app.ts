import * as path from "node:path";
import { App, CfnOutput, Duration, RemovalPolicy, Stack } from "aws-cdk-lib";
import * as ec2 from "aws-cdk-lib/aws-ec2";
import * as ecs from "aws-cdk-lib/aws-ecs";
import { ApplicationLoadBalancedFargateService } from "aws-cdk-lib/aws-ecs-patterns";
import { Platform } from "aws-cdk-lib/aws-ecr-assets";
import * as logs from "aws-cdk-lib/aws-logs";
import * as rds from "aws-cdk-lib/aws-rds";
import { Secret } from "aws-cdk-lib/aws-secretsmanager";

const CLUSTER_PORT = 7400;
const DATABASE = "auction_house_production"; // config/database.yml と同じ

const app = new App();
const stack = new Stack(app, "AuctionHouse", {
  env: { account: process.env.CDK_DEFAULT_ACCOUNT, region: process.env.CDK_DEFAULT_REGION },
});

// NAT ゲートウェイは高いので置かない。コンテナは公開サブネットに置き、入ってくる通信は
// セキュリティグループで止める。DB は外とつながらないサブネットに置く
const vpc = new ec2.Vpc(stack, "Vpc", {
  maxAzs: 2,
  natGateways: 0,
  subnetConfiguration: [
    { name: "app", subnetType: ec2.SubnetType.PUBLIC },
    { name: "db", subnetType: ec2.SubnetType.PRIVATE_ISOLATED },
  ],
});

const db = new rds.DatabaseInstance(stack, "Db", {
  engine: rds.DatabaseInstanceEngine.postgres({ version: rds.PostgresEngineVersion.VER_17 }),
  instanceType: ec2.InstanceType.of(ec2.InstanceClass.T4G, ec2.InstanceSize.MICRO),
  vpc,
  vpcSubnets: { subnetType: ec2.SubnetType.PRIVATE_ISOLATED },
  databaseName: DATABASE,
  credentials: rds.Credentials.fromGeneratedSecret("rabes"),
  allocatedStorage: 20,
  storageEncrypted: true,
  // 試すための構成なので、cdk destroy でデータごと消す
  backupRetention: Duration.days(0),
  removalPolicy: RemovalPolicy.DESTROY,
});

const randomSecret = (id: string) =>
  new Secret(stack, id, { generateSecretString: { passwordLength: 64, excludePunctuation: true } });

const logGroup = new logs.LogGroup(stack, "Logs", {
  retention: logs.RetentionDays.ONE_WEEK,
  removalPolicy: RemovalPolicy.DESTROY,
});

const web = new ApplicationLoadBalancedFargateService(stack, "Web", {
  vpc,
  desiredCount: 2,
  cpu: 512,
  memoryLimitMiB: 1024,
  assignPublicIp: true,
  taskSubnets: { subnetType: ec2.SubnetType.PUBLIC },
  // 新しい方を立ててから古い方を止める
  minHealthyPercent: 100,
  maxHealthyPercent: 200,
  circuitBreaker: { rollback: true },
  healthCheckGracePeriod: Duration.minutes(3),
  taskImageOptions: {
    image: ecs.ContainerImage.fromAsset(path.join(__dirname, "../../.."), {
      file: "examples/auction_house/Dockerfile",
      platform: Platform.LINUX_AMD64,
      exclude: [
        "*", "!rabes-core", "!rabes-rails", "!examples",
        "examples/auction_house/infra", "examples/auction_house/log", "examples/auction_house/tmp",
      ],
    }),
    containerName: "web",
    containerPort: 3000,
    environment: {
      RAILS_SSL: "false", // 証明書を用意していないので HTTP で受ける
      RABES_CLUSTER_PORT: String(CLUSTER_PORT),
      DATABASE_HOST: db.dbInstanceEndpointAddress,
    },
    secrets: {
      DATABASE_USER: ecs.Secret.fromSecretsManager(db.secret!, "username"),
      DATABASE_PASSWORD: ecs.Secret.fromSecretsManager(db.secret!, "password"),
      SECRET_KEY_BASE: ecs.Secret.fromSecretsManager(randomSecret("SecretKeyBase")),
      RABES_CLUSTER_SECRET: ecs.Secret.fromSecretsManager(randomSecret("ClusterSecret")),
    },
    logDriver: ecs.LogDrivers.awsLogs({ streamPrefix: "web", logGroup }),
  },
});
web.targetGroup.configureHealthCheck({ path: "/up", interval: Duration.seconds(10), healthyThresholdCount: 2 });
web.targetGroup.setAttribute("deregistration_delay.timeout_seconds", "10");

db.connections.allowDefaultPortFrom(web.service);
// Rabes のプロセス同士の通信。同じセキュリティグループの中だけに許可する
const [group] = web.service.connections.securityGroups;
group.addIngressRule(group, ec2.Port.tcp(CLUSTER_PORT), "Rabes cluster");

// check.sh が使う
new CfnOutput(stack, "Url", { value: `http://${web.loadBalancer.loadBalancerDnsName}` });
new CfnOutput(stack, "Cluster", { value: web.cluster.clusterName });
new CfnOutput(stack, "Service", { value: web.service.serviceName });
new CfnOutput(stack, "LogGroup", { value: logGroup.logGroupName });
