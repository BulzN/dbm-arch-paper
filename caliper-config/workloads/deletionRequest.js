'use strict';

const { WorkloadModuleBase } = require('@hyperledger/caliper-core');

class DeletionRequestWorkload extends WorkloadModuleBase {
    constructor() {
        super();
        this.txIndex = 0;
    }

    async initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext) {
        await super.initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext);
        this.workerIndex = workerIndex;
        this.assetPrefix = roundArguments.assetPrefix || 'pii';
        this.totalAssets = roundArguments.totalAssets || 5000;
    }

    /**
     * Full GDPR deletion request workflow (end-to-end):
     *  1. Read the asset to verify it exists
     *  2. Query audit trail for pre-deletion provenance
     *  3. Execute DeleteAssetErasure (triggers blockmatrix ledger-level erasure)
     *  4. Query audit trail to confirm deletion record was created
     */
    async submitTransaction() {
        this.txIndex++;
        const assetID = `${this.assetPrefix}_w${this.workerIndex}_${this.txIndex}`;

        // 1. Read asset (verify existence)
        await this.sutAdapter.sendRequests({
            contractId: 'iam',
            contractFunction: 'GetAsset',
            contractArguments: [assetID],
            readOnly: true
        });

        // 2. Pre-deletion audit check
        await this.sutAdapter.sendRequests({
            contractId: 'iam',
            contractFunction: 'QueryAuditByAsset',
            contractArguments: [assetID],
            readOnly: true
        });

        // 3. Execute erasure deletion
        await this.sutAdapter.sendRequests({
            contractId: 'iam',
            contractFunction: 'DeleteAssetErasure',
            contractArguments: [assetID, 'GDPR Article 17 - data subject erasure request'],
            readOnly: false
        });

        // 4. Post-deletion audit verification
        await this.sutAdapter.sendRequests({
            contractId: 'iam',
            contractFunction: 'QueryAuditByAsset',
            contractArguments: [assetID],
            readOnly: true
        });
    }
}

function createWorkloadModule() {
    return new DeletionRequestWorkload();
}

module.exports.createWorkloadModule = createWorkloadModule;
