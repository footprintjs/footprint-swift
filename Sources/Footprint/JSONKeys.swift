import Foundation

extension JSONDecoder {
  // Once a keyed container reaches Decodable, Foundation may already have
  // collapsed distinct spellings. Check incoming UTF-8 at the byte boundary.
  package func decodeFootprint<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    guard !data.contains(0) else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Expected UTF-8 JSON"))
    }
    // Plain ASCII without escapes cannot contain a pair of equivalent spellings.
    if data.contains(where: { $0 >= 128 || $0 == UInt8(ascii: "\\") }) {
      try checkObjectKeys(in: data)
    }
    return try decode(type, from: data)
  }
}

// Locate quoted tokens followed by a colon. Foundation still handles JSON
// syntax, unescaping (including surrogate pairs), and decoding the payload.
private func checkObjectKeys(in data: Data) throws {
  var objects = [Set<String>]()
  var openingQuote: Data.Index?
  var token: Range<Data.Index>?
  var escaped = false
  let keyDecoder = JSONDecoder()
  for i in data.indices {
    let byte = data[i]
    if let start = openingQuote {
      if escaped {
        escaped = false
      } else if byte == UInt8(ascii: "\\") {
        escaped = true
      } else if byte == UInt8(ascii: "\"") {
        token = start..<(i + 1)
        openingQuote = nil
      }
      continue
    }
    switch byte {
    case UInt8(ascii: "\""): openingQuote = i
    case UInt8(ascii: "{"): objects.append([])
    case UInt8(ascii: "}"): _ = objects.popLast()
    case UInt8(ascii: ":"):
      guard let range = token, let depth = objects.indices.last else { continue }
      token = nil
      let key = try keyDecoder.decode(String.self, from: data[range])
      let stored = objects[depth].insert(key).memberAfterInsert
      guard stored.utf8.elementsEqual(key.utf8) else {
        throw DecodingError.dataCorrupted(
          .init(codingPath: [], debugDescription: "Distinct JSON keys have equivalent Unicode spellings"))
      }
    default: break
    }
  }
}
