'use strict';

const { WorkloadModuleBase } = require('@hyperledger/caliper-core');

class IAMRegistrationWorkload extends WorkloadModuleBase {
    constructor() {
        super();
        this.txIndex = 0;
    }

    async initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext) {
        await super.initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext);
        this.workerIndex = workerIndex;
        this.userPrefix = roundArguments.userPrefix || 'user';
    }

    async submitTransaction() {
        this.txIndex++;
        const userID = `${this.userPrefix}_w${this.workerIndex}_${this.txIndex}`;

        // Step 1: Create user asset (identity record)
        const userData = JSON.stringify({
            username: userID,
            email: `${userID}@enterprise.example.com`,
            department: ['engineering', 'security', 'operations', 'compliance'][this.txIndex % 4],
            clearance: (this.txIndex % 5) + 1,
            region: ['eu-west', 'eu-central', 'us-east', 'ap-southeast'][this.txIndex % 4],
            registered: new Date().toISOString()
        });

        await this.sutAdapter.sendRequests({
            contractId: 'iam',
            contractFunction: 'PutAsset',
            contractArguments: [userID, 'identity', userData],
            readOnly: false
        });

        // Step 2: Assign default role
        await this.sutAdapter.sendRequests({
            contractId: 'iam',
            contractFunction: 'AssignRole',
            contractArguments: [userID, 'viewer'],
            readOnly: false
        });
    }
}

function createWorkloadModule() {
    return new IAMRegistrationWorkload();
}

module.exports.createWorkloadModule = createWorkloadModule;
