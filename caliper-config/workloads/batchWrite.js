'use strict';

const { WorkloadModuleBase } = require('@hyperledger/caliper-core');

class BatchWriteWorkload extends WorkloadModuleBase {
    constructor() {
        super();
        this.txIndex = 0;
    }

    async initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext) {
        await super.initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext);
        this.workerIndex = workerIndex;
        this.batchSize = roundArguments.batchSize || 10;
        this.assetPrefix = roundArguments.assetPrefix || 'batch';
        this.assetType = roundArguments.assetType || 'identity_record';
    }

    async submitTransaction() {
        this.txIndex++;
        const assetID = `${this.assetPrefix}_w${this.workerIndex}_${this.txIndex}`;
        const data = JSON.stringify({
            batch_id: `b${this.txIndex}`,
            records: Array.from({ length: this.batchSize }, (_, i) => ({
                id: `${assetID}_r${i}`,
                name: `Record ${i}`,
                email: `record${i}@batch${this.txIndex}.example.com`,
                timestamp: new Date().toISOString()
            }))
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
    return new BatchWriteWorkload();
}

module.exports.createWorkloadModule = createWorkloadModule;
