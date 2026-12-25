import Foundation

public struct StreamedTextChunk: Equatable, Sendable {
    public let text: String
    public let endsParagraph: Bool
    /// The position of `text` in all the text that the chunker received, as Unicode scalar
    /// offsets. Offsets start at the first character that is not whitespace. Scalar counts
    /// add up across `append` calls, also when one character arrives in two calls.
    public let sourceRange: Range<Int>?

    public init(text: String, endsParagraph: Bool, sourceRange: Range<Int>? = nil) {
        self.text = text
        self.endsParagraph = endsParagraph
        self.sourceRange = sourceRange
    }
}

public struct StreamingTextChunker: Sendable {
    private var buffer = ""
    private let maxCharacters: Int
    private let firstChunkMaxCharacters: Int
    private let minFirstChunkCharacters: Int
    /// The number of received Unicode scalars before `buffer`, from the first character that
    /// is not whitespace.
    private var consumedScalars = 0
    private var hasReceivedText = false
    private var hasEmittedFirstChunk = false

    public init(
        maxCharacters: Int = 250,
        firstChunkMaxCharacters: Int = 95,
        minFirstChunkCharacters: Int = 35
    ) {
        precondition(maxCharacters > 0)
        precondition(firstChunkMaxCharacters > 0)
        precondition(minFirstChunkCharacters >= 0)
        self.maxCharacters = maxCharacters
        self.firstChunkMaxCharacters = min(firstChunkMaxCharacters, maxCharacters)
        self.minFirstChunkCharacters = min(minFirstChunkCharacters, self.firstChunkMaxCharacters)
    }

    public mutating func append(_ text: String) -> [StreamedTextChunk] {
        buffer.append(text)
        var cursor = buffer.startIndex
        if !hasReceivedText {
            while cursor < buffer.endIndex, buffer[cursor].isWhitespace {
                buffer.formIndex(after: &cursor)
            }
            if cursor > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<cursor)
                cursor = buffer.startIndex
            }
            hasReceivedText = !buffer.isEmpty
        }
        var chunks: [StreamedTextChunk] = []

        // Scan forward with a local cursor and remove the consumed prefix once
        // at the end of append() so large pastes stay O(N).
        while let boundary = nextBoundary(from: cursor) {
            if let chunk = makeChunk(
                buffer[cursor..<boundary.contentEnd],
                endsParagraph: boundary.endsParagraph
            ) {
                chunks.append(chunk)
                hasEmittedFirstChunk = true
            }
            consumedScalars += buffer[cursor..<boundary.consumedEnd].unicodeScalars.count
            cursor = boundary.consumedEnd
            while cursor < buffer.endIndex, buffer[cursor].isWhitespace {
                consumedScalars += buffer[cursor].unicodeScalars.count
                buffer.formIndex(after: &cursor)
            }
        }
        if cursor > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<cursor)
        }

        return chunks
    }

    public mutating func flush() -> StreamedTextChunk? {
        let chunk = makeChunk(buffer[...], endsParagraph: false)
        if chunk != nil {
            hasEmittedFirstChunk = true
        }
        consumedScalars += buffer.unicodeScalars.count
        buffer.removeAll(keepingCapacity: true)
        return chunk
    }

    private func makeChunk(_ raw: Substring, endsParagraph: Bool) -> StreamedTextChunk? {
        let leading = raw.prefix(while: \.isWhitespace)
        var text = raw.dropFirst(leading.count)
        while let last = text.last, last.isWhitespace {
            text.removeLast()
        }
        guard !text.isEmpty else { return nil }
        let start = consumedScalars + leading.unicodeScalars.count
        return StreamedTextChunk(
            text: String(text),
            endsParagraph: endsParagraph,
            sourceRange: start..<(start + text.unicodeScalars.count)
        )
    }

    /// ASCII marks end a sentence when whitespace or the end of the received text follows.
    /// Stream clients may send a whole sentence with no commit and expect it to play.
    private static let terminators: Set<Character> = [".", "!", "?"]
    /// Full-width marks end a sentence with no space after them, as in CJK text.
    private static let fullWidthTerminators: Set<Character> = ["。", "！", "？"]

    private func nextBoundary(from start: String.Index) -> Boundary? {
        let paragraph = paragraphBoundary(from: start)
        let sentence = sentenceBoundary(from: start)
        switch (paragraph, sentence) {
        case let (paragraph?, sentence?):
            // A sentence end followed only by whitespace before the paragraph break ends
            // the paragraph too, so the paragraph pause is kept.
            if paragraph.contentEnd <= sentence.contentEnd
                || buffer[sentence.contentEnd..<paragraph.contentEnd].allSatisfy(\.isWhitespace)
            {
                return paragraph
            }
            return sentence
        case let (paragraph?, nil):
            return paragraph
        case let (nil, sentence?):
            return sentence
        case (nil, nil):
            break
        }

        guard let end = buffer.index(start, offsetBy: maxCharacters, limitedBy: buffer.endIndex)
        else {
            return nil
        }
        // Cut at the last space in the window so a word is not split, if there is one.
        if let space = buffer[start..<end].lastIndex(where: \.isWhitespace), space > start {
            return Boundary(contentEnd: space, consumedEnd: space, endsParagraph: false)
        }
        return Boundary(contentEnd: end, consumedEnd: end, endsParagraph: false)
    }

    /// Searches only the first `maxCharacters` characters (plus the break itself), so a
    /// long buffer is not rescanned for every chunk.
    private func paragraphBoundary(from start: String.Index) -> Boundary? {
        let searchEnd = buffer.index(start, offsetBy: maxCharacters + 2, limitedBy: buffer.endIndex)
            ?? buffer.endIndex
        guard let range = buffer[start..<searchEnd].range(of: "\n\n"),
              buffer.distance(from: start, to: range.lowerBound) <= maxCharacters
        else {
            return nil
        }
        return Boundary(
            contentEnd: range.lowerBound,
            consumedEnd: range.upperBound,
            endsParagraph: true
        )
    }

    /// For the first chunk of a stream, returns the first sentence end once it reaches
    /// `minFirstChunkCharacters` (capped at `firstChunkMaxCharacters` before falling back
    /// to the first sentence end within `maxCharacters`) for fast time-to-first-audio.
    /// Subsequent chunks coalesce sentences greedily up to `maxCharacters`.
    private func sentenceBoundary(from start: String.Index) -> Boundary? {
        var index = start
        var length = 0
        var candidate: Boundary?
        let fastFirstChunk = !hasEmittedFirstChunk
        while index < buffer.endIndex, length < maxCharacters {
            let character = buffer[index]
            let after = buffer.index(after: index)
            length += 1
            let endsSentence = Self.fullWidthTerminators.contains(character)
                || (Self.terminators.contains(character)
                    && (after == buffer.endIndex || buffer[after].isWhitespace))
            if endsSentence {
                let boundary = Boundary(contentEnd: after, consumedEnd: after, endsParagraph: false)
                if fastFirstChunk {
                    if length >= minFirstChunkCharacters {
                        if let prior = candidate, length > firstChunkMaxCharacters {
                            return prior
                        }
                        return boundary
                    }
                    candidate = boundary
                } else {
                    candidate = boundary
                }
            }
            index = after
        }
        return candidate
    }

    private struct Boundary {
        let contentEnd: String.Index
        let consumedEnd: String.Index
        let endsParagraph: Bool
    }
}
