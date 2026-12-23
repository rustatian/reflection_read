import Foundation

public protocol AiAPIClientProtocol: Sendable {
    func transcribeAudio(_ input: TranscribeAudioInput) async throws(APIError) -> String
    func generateReflection(_ input: GenerateReflectionInput) async throws(APIError) -> StatelessReflectionResult
    func generateInsight(_ input: GenerateInsightInput) async throws(APIError) -> String
    func suggestBookSkills(title: String, author: String, subjects: [String]) async throws(APIError) -> [String]
    func summarizeNote(_ input: SummarizeNoteInput) async throws(APIError) -> String
    func askBookNotes(_ input: AskBookNotesInput) async throws(APIError) -> AskBookNotesResult
    func generateReflectQuestion(_ input: GenerateReflectQuestionInput) async throws(APIError) -> ReflectQuestionResult
    func suggestActionOptions(_ input: SuggestActionOptionsInput) async throws(APIError) -> ActionOptionsResult
}
