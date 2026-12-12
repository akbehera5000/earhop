import Foundation

struct AudioMove {
    static func parse(_ value: String) -> (verb: String, profile: String, token: String)? {
        let fields = value.split(separator: "|").map(String.init)
        guard fields.count == 3, fields[0] == "offer",
              ["airpods", "buds"].contains(fields[1]), UUID(uuidString: fields[2]) != nil else { return nil }
        return (fields[0], fields[1], fields[2])
    }
}
