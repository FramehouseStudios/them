import Foundation
import Testing
@testable import ScreenplayStudio

@Test func movingTwoIntegrityBlocksPreservesEverySurvivingByte() throws {
    let first = "  Can you help with block one?\r\nCan you help with its ending? "
    let second = "Can you help with block two?"
    let leading = "\r\n\n\r\n"
    let between = "\rMAYA\r\nStay until morning.  \n\r\n"
    let trailing = "\nINT. ROOM - NIGHT\r\n\n"
    let draft = leading + first + "\n" + between + second + "\r\n" + trailing
    let issues = FountainFormatter.screenplayIntegrityIssues(in: draft)
    try #require(issues.count == 2)

    let result = try #require(FountainFormatter.resolvingIntegrityIssues([issues[1], issues[0]], in: draft))
    #expect(result.blocks.map { Data($0.utf8) } == [Data(second.utf8), Data(first.utf8)])
    #expect(Data(result.remainingDraft.utf8) == Data((leading + between + trailing).utf8))
}

@Test func movingOnlyTheFinalUnterminatedIntegrityBlockRetainsEarlierIssue() throws {
    let kept = "Can you help with block one?\r\n\r\nMAYA\nStay until morning.\n\n"
    let final = "Can you help with the ending?  "
    let draft = kept + final
    let issues = FountainFormatter.screenplayIntegrityIssues(in: draft)
    try #require(issues.count == 2)
    let result = try #require(FountainFormatter.resolvingIntegrityIssues([issues[1]], in: draft))
    #expect(result.blocks.map { Data($0.utf8) } == [Data(final.utf8)])
    #expect(Data(result.remainingDraft.utf8) == Data(kept.utf8))
}

@Test func staleInvisibleOrCanonicallyEquivalentEditsRejectTheWholeMove() throws {
    let anchor = "Can you help with block one?\n\n"
    let prefix = "Can you help " + String(repeating: "with this ", count: 16)
    let original = anchor + prefix + "caf\u{e9}?"
    let before = FountainFormatter.screenplayIntegrityIssues(in: original)
    try #require(before.count == 2)
    #expect(before[1].preview.count == 140)
    for changed in [anchor + prefix + "stage?", anchor + prefix + "cafe\u{301}?"] {
        let after = FountainFormatter.screenplayIntegrityIssues(in: changed)
        try #require(after.count == 2)
        #expect(before[1].preview == after[1].preview)
        #expect(Data(original.utf8) != Data(changed.utf8))
        #expect(FountainFormatter.resolvingIntegrityIssues(before, in: changed) == nil)
    }
    #expect(FountainFormatter.resolvingIntegrityIssues([before[0], before[0]], in: original) == nil)
}

@Test func dialogueQuestionsStayOnThePageAndOnlyTheStandaloneNoteIsOfferedForReview() throws {
    let script = "JUNE\nCan't we use clapping from another show?\n\nHAL\n(through his teeth)\nI get to keep this face?\n\n@Ro\nCan you help me?\n\nCan you help with the ending?"
    let issues = FountainFormatter.screenplayIntegrityIssues(in: script)
    #expect(issues.map(\.preview) == ["Can you help with the ending?"])
}
