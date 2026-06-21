import XCTest
@testable import AgentNotifier

final class RemoteSSHConfigTests: XCTestCase {
    func testInputParserAcceptsPlainAlias() throws {
        let draft = try XCTUnwrap(RemoteSSHInputParser.parse("anydev"))

        XCTAssertEqual(draft.name, "anydev")
        XCTAssertEqual(draft.host, "anydev")
        XCTAssertEqual(draft.user, "")
        XCTAssertNil(draft.port)
        XCTAssertEqual(draft.extraSSHArguments, [])
    }

    func testInputParserAcceptsUserHostPort() throws {
        let draft = try XCTUnwrap(RemoteSSHInputParser.parse("alice@example.com:2222"))

        XCTAssertEqual(draft.host, "example.com")
        XCTAssertEqual(draft.user, "alice")
        XCTAssertEqual(draft.port, 2222)
    }

    func testInputParserAcceptsSSHCommandWithJumpHostAndIdentity() throws {
        let draft = try XCTUnwrap(
            RemoteSSHInputParser.parse("ssh -J bastion -i ~/.ssh/dev -p 2200 alice@example.com")
        )

        XCTAssertEqual(draft.host, "example.com")
        XCTAssertEqual(draft.user, "alice")
        XCTAssertEqual(draft.port, 2200)
        XCTAssertEqual(draft.identityFile, "~/.ssh/dev")
        XCTAssertEqual(draft.extraSSHArguments, ["-J", "bastion"])
    }

    func testInputParserPreservesQuotedSSHOptions() throws {
        let draft = try XCTUnwrap(
            RemoteSSHInputParser.parse(#"ssh -F "/tmp/ssh config" -o UserKnownHostsFile="/tmp/known hosts" devbox"#)
        )

        XCTAssertEqual(draft.host, "devbox")
        XCTAssertEqual(draft.extraSSHArguments, [
            "-F", "/tmp/ssh config",
            "-o", "UserKnownHostsFile=/tmp/known hosts",
        ])
    }

    func testInputParserDropsAgentForwardingShortOption() throws {
        let draft = try XCTUnwrap(
            RemoteSSHInputParser.parse("ssh -A -J bastion -i ~/.ssh/dev alice@example.com")
        )

        XCTAssertEqual(draft.host, "example.com")
        XCTAssertEqual(draft.user, "alice")
        XCTAssertEqual(draft.identityFile, "~/.ssh/dev")
        XCTAssertEqual(draft.extraSSHArguments, ["-J", "bastion"])
    }

    func testInputParserDropsForwardAgentOptionVariants() throws {
        let draft = try XCTUnwrap(
            RemoteSSHInputParser.parse(
                #"ssh -o ForwardAgent=yes -oForwardAgent=/tmp/agent.sock -o "ForwardAgent yes" -o UserKnownHostsFile=/tmp/known_hosts devbox"#
            )
        )

        XCTAssertEqual(draft.host, "devbox")
        XCTAssertEqual(draft.extraSSHArguments, [
            "-o", "UserKnownHostsFile=/tmp/known_hosts",
        ])
    }

    func testInputParserAcceptsSSHURL() throws {
        let draft = try XCTUnwrap(RemoteSSHInputParser.parse("ssh://alice@example.com:2200"))

        XCTAssertEqual(draft.host, "example.com")
        XCTAssertEqual(draft.user, "alice")
        XCTAssertEqual(draft.port, 2200)
    }

    func testShellWordsRejectsUnclosedQuote() {
        XCTAssertNil(RemoteSSHInputParser.shellWords(#"-J "bastion"#))
    }

    func testSSHConfigParserImportsConcreteHostAliases() {
        let config = """
        Host *
          ServerAliveInterval 10

        Host anydev devcloud
          HostName 10.0.0.10
          User user00
          Port 2222
          IdentityFile ~/.ssh/dev_ed25519

        Host *.internal !blocked
          User nobody

        Match host special
          User ignored

        Host mac-mini
          HostName mac-mini.local
          User okarin
        """

        let drafts = RemoteSSHConfigParser.parse(config)

        XCTAssertEqual(drafts.map(\.host), ["anydev", "devcloud", "mac-mini"])
        XCTAssertEqual(drafts[0].user, "user00")
        XCTAssertEqual(drafts[0].port, 2222)
        XCTAssertEqual(drafts[0].identityFile, "~/.ssh/dev_ed25519")
        XCTAssertEqual(drafts[1].user, "user00")
        XCTAssertEqual(drafts[2].user, "okarin")
        XCTAssertNil(drafts[2].port)
    }

    func testSSHConfigParserSkipsKnownGitOnlyAliasesForRemoteImport() {
        let config = """
        Host github.com
          HostName github.com
          User git

        Host git.woa.com
          User git

        Host anydev
          HostName 10.0.0.10
          User user00
        """

        let result = RemoteSSHConfigParser.parseWithMetadata(config)

        XCTAssertEqual(result.drafts.map(\.host), ["anydev"])
        XCTAssertEqual(result.skippedGitOnlyAliases, ["github.com", "git.woa.com"])
    }

    func testSSHConfigParserKeepsGitUserOnNonGitServiceHost() {
        let config = """
        Host buildbox
          HostName buildbox.internal
          User git

        Host corp-git
          HostName git.internal.example
          User git
        """

        let result = RemoteSSHConfigParser.parseWithMetadata(config)

        XCTAssertEqual(result.drafts.map(\.host), ["buildbox", "corp-git"])
        XCTAssertEqual(result.skippedGitOnlyAliases, [])
    }

    func testSSHConfigParserKeepsQuotedAliasAndStripsComments() {
        let config = #"""
        Host "dev box" # work machine
          User "alice"
          IdentityFile "~/.ssh/dev box"
        """#

        let drafts = RemoteSSHConfigParser.parse(config)

        XCTAssertEqual(drafts.count, 1)
        XCTAssertEqual(drafts[0].host, "dev box")
        XCTAssertEqual(drafts[0].user, "alice")
        XCTAssertEqual(drafts[0].identityFile, "~/.ssh/dev box")
    }
}
