#!/usr/bin/env node
import * as cdk from 'aws-cdk-lib';
import { AccessStack } from '../lib/access-stack';
import { GatewayStack } from '../lib/claude-gateway-stack';
import { deploymentConfigFromApp } from '../lib/deployment-config';
import { NetworkStack } from '../lib/network-stack';

const app = new cdk.App();
const config = deploymentConfigFromApp(app);
const env = { account: process.env.CDK_DEFAULT_ACCOUNT, region: config.region };

const network = new NetworkStack(app, 'ClaudeGatewayNetworkStack', {
  env,
  description: 'Claude Apps Gateway network: VPC and complete subnet tiers',
  config,
});

const access = new AccessStack(app, 'ClaudeGatewayAccessStack', {
  env,
  description: 'Claude Apps Gateway private access, endpoints, DNS and TLS',
  config,
  network,
});
access.addStackDependency(network);

const runtimeTaskSubnets = config.mode === 'express'
  ? network.appSubnets.slice(0, 1)
  : network.appSubnets;

const runtime = new GatewayStack(app, 'ClaudeGatewayStack', {
  env,
  description: 'Private Claude Apps Gateway on Amazon Bedrock with Microsoft Entra ID',
  gatewayName: config.gatewayName,
  bedrockRegion: config.region,
  publicUrl: `https://${config.gatewayHostname}`,
  adminPublicUrl: `https://${config.adminHostname}`,
  imageTag: config.imageTag,
  adminImageTag: config.adminImageTag,
  vpc: network.vpc,
  appSubnets: network.appSubnets,
  dbSubnets: network.dbSubnets,
  taskSubnets: runtimeTaskSubnets,
  certificate: access.certificate,
  privateZone: access.privateZone,
  ingressSecurityGroup: access.ingressSecurityGroup,
  ingressCidr: access.ingressCidr,
  gatewayAdditionalSecurityGroups: access.gatewayEndpointClientSecurityGroup
    ? [access.gatewayEndpointClientSecurityGroup]
    : [],
  adminAdditionalSecurityGroups: access.adminEndpointClientSecurityGroup
    ? [access.adminEndpointClientSecurityGroup]
    : [],
  createVpcEndpoints: false,
  gatewayTaskCount: config.gatewayTaskCount,
  adminTaskCount: config.adminTaskCount,
  rdsMultiAz: config.rdsMultiAz,
  retainData: config.retainData,
  enabledModelIds: config.enabledModelIds,
  adminRole: config.adminRole,
  imageReady: config.imageReady,
  deploymentId: config.deploymentId,
});
if (config.imageReady) runtime.addStackDependency(access);

app.synth();
