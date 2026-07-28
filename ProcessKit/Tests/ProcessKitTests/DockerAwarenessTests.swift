import Testing

@testable import ProcessKit

@Suite("DockerAwareness")
struct DockerAwarenessTests {

    @Test("detects detached docker run variants", arguments: [
        "docker run -d nginx",
        "docker run --detach nginx",
        "docker run -dit ubuntu bash",
        "docker run -itd ubuntu",
        "docker container run -d redis",
        "/usr/local/bin/docker run -d nginx",
        "docker run --detach=true nginx",
    ])
    func detectsDetached(_ command: String) {
        #expect(DockerAwareness.isDetachedDockerRun(command))
        #expect(DockerAwareness.warning(for: command) != nil)
    }

    @Test("does not flag foreground or non-run docker commands", arguments: [
        "docker run nginx",
        "docker run -it ubuntu bash",
        "docker ps",
        "docker build -d .",          // -d here is not `run`
        "docker stop mycontainer",
        "python3 -m http.server",
        "echo docker run -d",         // echo, not docker
    ])
    func ignoresOthers(_ command: String) {
        #expect(!DockerAwareness.isDetachedDockerRun(command))
        #expect(DockerAwareness.warning(for: command) == nil)
    }
}
