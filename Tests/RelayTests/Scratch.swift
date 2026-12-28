import Foundation
@testable import Relay

func scratch() throws -> URL {
    let dir = URL(fileURLWithPath: "/private/tmp").appending(path: "RelayTest-" + UUID().uuidString)
    try LocalFiles.directory(dir)
    return dir
}
