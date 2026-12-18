import Foundation
import Testing

@testable import OpenJournalCore

struct HomeAddressTests {
    @Test(arguments: [
        "http://server.local:8097",
        "http://Server.LOCAL:8097/journal/",
        "http://server.local.:8097",
        "http://home.server.local",
        "http://10.0.0.5:8097",
        "http://10.255.255.255",
        "http://172.16.0.1:2283",
        "http://172.31.255.254",
        "http://192.168.1.20:2283",
        "http://169.254.10.10",
        "http://[fd12:3456::1]:8097",
        "http://[fc00::1]",
        "http://[fe80::1]:8097",
        "http://[fe80::1%25en0]:8097",
        "http://[febf::1]",
        "https://journal.example.com",
        "https://192.0.2.7:8096",
        "HTTP://server.local",
    ])
    func allowed(_ text: String) throws {
        let url = try #require(URL(string: text))
        #expect(HomeAddress.isAllowed(url), "\(text)")
    }

    @Test(arguments: [
        "http://journal.example.com",
        "http://local",
        "http://.local",
        "http://server.local.example.com",
        "http://serverlocal",
        "http://localhost:8097",
        "http://127.0.0.1:8097",
        "http://8.8.8.8",
        "http://11.0.0.1",
        "http://172.15.0.1",
        "http://172.32.0.1",
        "http://192.169.1.1",
        "http://169.255.0.1",
        "http://10.0.0",
        "http://10.0.0.256",
        "http://[2001:db8::1]",
        "http://[::1]",
        "http://[fec0::1]",
        "http://[::ffff:192.168.1.1]",
        "http://user:secret@server.local",
        "http://user@server.local",
        "https://user:secret@journal.example.com",
        "ftp://server.local",
        "server.local:8097",
        "http://",
    ])
    func refused(_ text: String) throws {
        let url = try #require(URL(string: text))
        #expect(!HomeAddress.isAllowed(url), "\(text)")
    }

    /// Home addresses are stored lowercase and without a trailing dot, as the network reports them back.
    @Test func normalized() throws {
        let cases = [
            ("HTTP://HomeServer.LOCAL.:8097/Journal/", "http://homeserver.local:8097/Journal/"),
            ("http://homeserver.local:8097", "http://homeserver.local:8097"),
            ("http://[FD00::1]:8097", "http://[fd00::1]:8097"),
            ("https://Journal.Example.COM", "https://journal.example.com"),
        ]
        for (text, expected) in cases {
            #expect(HomeAddress.normalized(try #require(URL(string: text))).absoluteString == expected, "\(text)")
        }
    }

    @Test func refusalMessage() {
        #expect(HomeAddress.refusedMessage == "Use a home address on your local network (for example a .local name).")
    }
}
