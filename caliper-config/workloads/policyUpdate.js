'use strict';

const { WorkloadModuleBase } = require('@hyperledger/caliper-core');

class PolicyUpdateWorkload extends WorkloadModuleBase {
    constructor() {
        super();
        this.txIndex = 0;
    }

    async initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext) {
        await super.initializeWorkloadModule(workerIndex, totalWorkers, roundIndex, roundArguments, sutAdapter, sutContext);
        this.workerIndex = workerIndex;
        this.policyPrefix = roundArguments.policyPrefix || 'pol';
    }

    async submitTransaction() {
        this.txIndex++;
        const policyID = `${this.policyPrefix}_w${this.workerIndex}_${this.txIndex}`;

        const resources = ['identity:*', 'audit:*', 'asset:pii:*', 'asset:financial:*'];
        const actions = ['read', 'write', 'delete', '*'];
        const effects = ['allow', 'deny'];

        const policy = {
            id: policyID,
            name: `Policy ${policyID}`,
            description: `Auto-generated policy for benchmark`,
            effect: effects[this.txIndex % 2],
            resource: resources[this.txIndex % resources.length],
            action: actions[this.txIndex % actions.length],
            conditions: [
                {
                    attribute: 'security_clearance',
                    operator: 'gte',
                    value: String((this.txIndex % 4) + 1)
                },
                {
                    attribute: 'risk_score',
                    operator: 'lt',
                    value: '0.7'
                }
            ],
            priority: (this.txIndex % 10) * 10
        };

        await this.sutAdapter.sendRequests({
            contractId: 'iam',
            contractFunction: 'CreatePolicy',
            contractArguments: [JSON.stringify(policy)],
            readOnly: false
        });
    }
}

function createWorkloadModule() {
    return new PolicyUpdateWorkload();
}

module.exports.createWorkloadModule = createWorkloadModule;
