package main

import (
	"fmt"
	"os"

	"github.com/hyperledger/fabric-chaincode-go/shim"
	"github.com/hyperledger/fabric-contract-api-go/contractapi"
)

func main() {
	contract := new(IAMContract)
	contract.Name = "iam"
	contract.Info.Title = "DBM IAM Chaincode"
	contract.Info.Description = "RBAC/ABAC Identity and Access Management with GDPR-compliant erasure via Data Block Matrix"
	contract.Info.Version = "1.0.0"

	chaincode, err := contractapi.NewChaincode(contract)
	if err != nil {
		fmt.Fprintf(os.Stderr, "error creating chaincode: %v\n", err)
		os.Exit(1)
	}

	ccid := os.Getenv("CHAINCODE_ID")
	addr := os.Getenv("CHAINCODE_SERVER_ADDRESS")
	if ccid != "" && addr != "" {
		server := &shim.ChaincodeServer{
			CCID:    ccid,
			Address: addr,
			CC:      chaincode,
			TLSProps: shim.TLSProperties{
				Disabled: true,
			},
		}
		if err := server.Start(); err != nil {
			fmt.Fprintf(os.Stderr, "error starting chaincode server: %v\n", err)
			os.Exit(1)
		}
	} else {
		if err := chaincode.Start(); err != nil {
			fmt.Fprintf(os.Stderr, "error starting chaincode: %v\n", err)
			os.Exit(1)
		}
	}
}
