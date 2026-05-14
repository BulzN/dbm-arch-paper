'use strict';

const { WorkloadModuleBase } = require('@hyperledger/caliper-core');

class GetAssetWorkload extends WorkloadModuleBase {
    constructor() {
        super();
    }

    async initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext) {
        await super.initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext);
        this.assetPrefix = roundArguments.assetPrefix || 'asset';
        this.totalAssets = roundArguments.totalAssets || 10000;
    }

    async submitTransaction() {
        const idx = Math.floor(Math.random() * this.totalAssets) + 1;
        const assetID = `${this.assetPrefix}_w0_${idx}`;

        const request = {
            contractId: 'iam',
            contractFunction: 'GetAsset',
            contractArguments: [assetID],
            readOnly: true
        };

        await this.sutAdapter.sendRequests(request);
    }
}

function createWorkloadModule() {
    return new GetAssetWorkload();
}

module.exports.createWorkloadModule = createWorkloadModule;
