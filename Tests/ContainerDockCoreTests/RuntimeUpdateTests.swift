import Testing
@testable import ContainerDockCore

@Test func parsesInstalledRuntimeVersionsInCanonicalOrder() {
    let raw = """
    runc\t1.1.15+ds1-2+deb13u1
    containerd\t1.7.24~ds1-6+deb13u1
    docker.io\t26.1.5+dfsg1-9+deb13u1+b1
    ignored\t1.0.0
    """
    let parsed = RuntimeUpdatePlan.parseInstalledVersions(raw)
    #expect(parsed == [
        RuntimePackageVersion(package: "docker.io", version: "26.1.5+dfsg1-9+deb13u1+b1"),
        RuntimePackageVersion(package: "containerd", version: "1.7.24~ds1-6+deb13u1"),
        RuntimePackageVersion(package: "runc", version: "1.1.15+ds1-2+deb13u1"),
    ])
}

@Test func parsesUpgradablePackagesFromAptSimulation() {
    let simulation = """
    NOTE: This is only a simulation!
    Inst containerd [1.7.24~ds1-6+deb13u1] (1.7.24~ds1-6+deb13u2 Debian-Security:13/stable-security [arm64])
    Inst libc6 [2.41-1] (2.41-2 Debian-Security:13/stable-security [arm64])
    Inst runc [1.1.15+ds1-2] (1.1.15+ds1-2+deb13u1 Debian-Security:13/stable-security [arm64])
    Conf containerd (1.7.24~ds1-6+deb13u2 Debian-Security:13/stable-security [arm64])
    """
    let upgradable = RuntimeUpdatePlan.parseUpgradablePackages(
        simulation,
        among: ["docker.io", "containerd", "runc"]
    )
    #expect(upgradable == ["containerd", "runc"])
}

@Test func formatsColimaStylePreviousAndCurrentVersionReport() {
    let previous = "client: v29.10.2\nserver: v26.1.5+dfsg1"
    let current = "client: v29.10.2\nserver: v26.1.5+dfsg1"
    let formatted = RuntimeUpdatePlan.formatVersionReport(previous: previous, current: current)
    #expect(formatted == """

    Previous
    client: v29.10.2
    server: v26.1.5+dfsg1

    Current
    client: v29.10.2
    server: v26.1.5+dfsg1
    """)
}
