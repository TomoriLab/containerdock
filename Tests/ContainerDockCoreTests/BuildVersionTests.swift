import Testing
@testable import ContainerDockCore

@Test func formatsShortVersionLineLikeColima() {
    #expect(BuildVersion.formatShort(version: "0.1.1") == "containerdock version 0.1.1")
    #expect(BuildVersion.formatShort() == "containerdock version \(BuildVersion.current)")
}

@Test func formatsDetailedVersionWithoutRunningRuntime() {
    let output = BuildVersion.formatDetailed(version: "0.1.1")
    #expect(output == "containerdock version 0.1.1")
}

@Test func formatsDetailedVersionWithRunningRuntime() {
    let output = BuildVersion.formatDetailed(
        version: "0.1.1",
        runtime: "docker",
        arch: "aarch64",
        dockerVersion: "client: v29.10.2\nserver: v26.1.5+dfsg1"
    )
    #expect(output == """
    containerdock version 0.1.1

    runtime: docker
    arch: aarch64
    client: v29.10.2
    server: v26.1.5+dfsg1
    """)
}
