import SpeclyCore
import Testing

@Suite struct VariableNameRulesTests {
    @Test func baseURLFromAnEnvironmentFileDoesNotBlockSaving() {
        #expect(VariableNameRules.problem(name: "baseUrl", original: "baseUrl", allowsBaseURL: true) == nil)
        // Imports also store a default `baseUrl` on the collection, where a new one may not be added.
        #expect(VariableNameRules.problem(name: "baseUrl", original: "baseUrl", allowsBaseURL: false) == nil)
    }

    @Test func diskEnvironmentAcceptsANewBaseURLButNoOtherBuiltIn() {
        #expect(VariableNameRules.problem(name: "baseUrl", original: nil, allowsBaseURL: true) == nil)
        #expect(VariableNameRules.problem(name: "baseUrl", original: "host", allowsBaseURL: true) == nil)
        for name in VariableNameRules.builtIn.subtracting(["baseUrl"]) {
            #expect(VariableNameRules.problem(name: name, original: nil, allowsBaseURL: true) == .builtIn)
        }
    }

    @Test func liveModeRefusesBuiltInNamesTheUserAdds() {
        for name in VariableNameRules.builtIn {
            #expect(VariableNameRules.problem(name: name, original: nil, allowsBaseURL: false) == .builtIn)
            #expect(VariableNameRules.problem(name: name, original: "mine", allowsBaseURL: false) == .builtIn)
        }
    }

    @Test func malformedNamesAreRefusedOnlyWhenTyped() {
        for name in ["", "$guid", "user id", "a/b"] {
            #expect(VariableNameRules.problem(name: name, original: nil, allowsBaseURL: true) == .malformed)
        }
        #expect(VariableNameRules.problem(name: "user id", original: "user id", allowsBaseURL: false) == nil)
        #expect(VariableNameRules.problem(name: "user_id.v-2", original: nil, allowsBaseURL: false) == nil)
    }
}
