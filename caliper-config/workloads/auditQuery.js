'use strict';

const { WorkloadModuleBase } = require('@hyperledger/caliper-core');

class AuditQueryWorkload extends WorkloadModuleBase {
    constructor() {
        super();
    }

    async initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext) {
        await super.initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext);
        this.assetPrefix = roundArguments.assetPrefix || 'asset';
        this.totalAssets = roundArguments.totalAssets || 1000;
    }

    async submitTransaction() {
        const idx = Math.floor(Math.random() * this.totalAssets) + 1;
        const assetID = `${this.assetPrefix}_w0_${idx}`;

        await this.sutAdapter.sendRequests({
            contractId: 'iam',
            contractFunction: 'QueryAuditByAsset',
            contractArguments: [assetID],
            readOnly: true
        });
    }
}

function createWorkloadModule() {
    return new AuditQueryWorkload();
}

module.exports.createWorkloadModule = createWorkloadModule;
