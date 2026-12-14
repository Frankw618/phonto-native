@testable import PhontoCore

/// Tests publish a simulated request without owning a live GUI lease.
extension AutomationControl {
    func publishManualRequest(_ request: AutomationManualRequest) throws {
        try AutomationStore(rootURL: rootURL).withNewWorkAdmission {
            try publishManualRequestUnderRulesLease(request)
        }
    }
}
