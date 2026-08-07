#!/usr/bin/env node
import * as cdk from 'aws-cdk-lib';
import { GatewayStack } from '../lib/claude-gateway-stack';

const app = new cdk.App();
const context = (key: string): string | undefined => app.node.tryGetContext(key);
const csv = (key: string): string[] | undefined => {
  const value = context(key);
  return value ? value.split(',').map((item) => item.trim()).filter(Boolean) : undefined;
};

const region = context('region') ?? process.env.CDK_DEFAULT_REGION ?? 'ap-southeast-2';
const claudeVersion = context('claudeVersion') ?? '2.1.218';

new GatewayStack(app, 'ClaudeGatewayStack', {
  env: { account: process.env.CDK_DEFAULT_ACCOUNT, region },
  description: 'Private Claude Apps Gateway on Amazon Bedrock with Microsoft Entra ID',
  gatewayName: context('gatewayName'),
  bedrockRegion: context('bedrockRegion') ?? region,
  publicUrl: context('publicUrl'),
  adminPublicUrl: context('adminPublicUrl'),
  imageTag: context('imageTag') ?? claudeVersion,
  adminImageTag: context('adminImageTag') ?? 'latest',
  certArn: context('certArn'),
  zoneName: context('zoneName'),
  zoneId: context('zoneId'),
  vpcId: context('vpcId'),
  vpcCidr: context('vpcCidr'),
  availabilityZones: csv('availabilityZones'),
  appSubnetIds: csv('appSubnetIds'),
  dbSubnetIds: csv('dbSubnetIds'),
  appSubnetRouteTableIds: csv('appSubnetRouteTableIds'),
  ingressSecurityGroupId: context('ingressSecurityGroupId'),
  ingressCidr: context('ingressCidr'),
  createVpcEndpoints: context('createVpcEndpoints') !== 'false',
  adminRole: context('adminRole') ?? 'ClaudeGateway.Admin',
  enabledModelIds: csv('enabledModelIds'),
  imageReady: context('imageReady') !== 'false',
});

app.synth();
