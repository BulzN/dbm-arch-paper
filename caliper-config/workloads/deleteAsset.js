'use strict';

const { WorkloadModuleBase } = require('@hyperledger/caliper-core');

class DeleteAssetWorkload extends WorkloadModuleBase {
    constructor() {
        super();
        this.deleteIndex = 0;
    }

    async initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext) {
        await super.initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext);
        this.workerIndex = workerIndex;
        this.assetPrefix = roundArguments.assetPrefix || 'asset';
        this.totalAssets = roundArguments.totalAssets || 10000;
    }

    async submitTransaction() {
        this.deleteIndex++;
        const assetID = `${this.assetPrefix}_w${this.workerIndex}_${this.deleteIndex}`;

        const request = {
            contractId: 'iam',
            contractFunction: 'DeleteAssetErasure',
            contractArguments: [assetID, 'GDPR Article 17 request'],
            readOnly: false
        };

        await this.sutAdapter.sendRequests(request);
    }
}

function createWorkloadModule() {
    return new DeleteAssetWorkload();
}

module.exports.createWorkloadModule = createWorkloadModule;
