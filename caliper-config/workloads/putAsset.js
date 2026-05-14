'use strict';

const { WorkloadModuleBase } = require('@hyperledger/caliper-core');

class PutAssetWorkload extends WorkloadModuleBase {
    constructor() {
        super();
        this.txIndex = 0;
    }

    async initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext) {
        await super.initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext);
        this.workerIndex = workerIndex;
        this.assetPrefix = roundArguments.assetPrefix || 'asset';
        this.assetType = roundArguments.assetType || 'identity';
    }

    async submitTransaction() {
        this.txIndex++;
        const assetID = `${this.assetPrefix}_w${this.workerIndex}_${this.txIndex}`;
        const data = JSON.stringify({
            name: `User ${this.txIndex}`,
            email: `user${this.txIndex}@org${this.workerIndex}.example.com`,
            department: 'engineering',
            clearance: Math.floor(Math.random() * 5) + 1,
            created: new Date().toISOString()
        });

        const request = {
            contractId: 'iam',
            contractFunction: 'PutAsset',
            contractArguments: [assetID, this.assetType, data],
            readOnly: false
        };

        await this.sutAdapter.sendRequests(request);
    }
}

function createWorkloadModule() {
    return new PutAssetWorkload();
}

module.exports.createWorkloadModule = createWorkloadModule;
