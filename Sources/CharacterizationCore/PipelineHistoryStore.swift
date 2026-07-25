import Foundation
@preconcurrency import CoreData

enum PipelineHistoryStoreError: LocalizedError {
    case selectedTextTooLarge
    case capturedSelectionTooLarge
    case storeUnavailable(String)
    case operationFailed(operation: String, message: String)
    case duplicateIdentifier
    case historyEntryNotFound

    var errorDescription: String? {
        switch self {
        case .selectedTextTooLarge:
            return "Edit Mode selected text exceeds the history size limit."
        case .capturedSelectionTooLarge:
            return "Captured context selection exceeds the history size limit."
        case .storeUnavailable(let message):
            return "Run history is unavailable: \(message)"
        case .operationFailed(let operation, let message):
            return "Run history \(operation) failed: \(message)"
        case .duplicateIdentifier:
            return "A run history entry with this identifier already exists."
        case .historyEntryNotFound:
            return "The run history entry no longer exists."
        }
    }
}

final class PipelineHistoryStore {
    enum Operation: Hashable {
        case persistentStoreLoad
        case historyFetch
        case mutationFetch
        case save
    }

    enum StorageLocation {
        case applicationSupport
        case sqlite(URL)
        case inMemory
    }

    private let container: NSPersistentContainer
    private let isStoreLoaded: Bool
    private let storeLoadError: Error?
    private let failureProvider: (Operation) -> Error?
    private static let managedObjectModel = makeModel()

    convenience init() {
        self.init(storage: .applicationSupport)
    }

    init(
        storage: StorageLocation,
        failureProvider: @escaping (Operation) -> Error? = { _ in nil }
    ) {
        self.failureProvider = failureProvider
        container = NSPersistentContainer(
            name: "PipelineHistory",
            managedObjectModel: Self.managedObjectModel
        )

        var storeURL: URL?
        switch storage {
        case .applicationSupport:
            if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let appName = AppName.displayName
                let baseURL = appSupport.appendingPathComponent(appName, isDirectory: true)
                try? FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
                storeURL = baseURL.appendingPathComponent("PipelineHistory.sqlite")
            }
        case .sqlite(let url):
            storeURL = url
        case .inMemory:
            let description = NSPersistentStoreDescription()
            description.type = NSInMemoryStoreType
            container.persistentStoreDescriptions = [description]
        }

        if let storeURL {
            let description = NSPersistentStoreDescription(url: storeURL)
            description.shouldMigrateStoreAutomatically = true
            description.shouldInferMappingModelAutomatically = true
            container.persistentStoreDescriptions = [description]
        } else if case .applicationSupport = storage {
            container.persistentStoreDescriptions = [NSPersistentStoreDescription()]
        }

        let loadError = failureProvider(.persistentStoreLoad)
            ?? Self.loadPersistentStoresSynchronously(container: container)
        if loadError == nil {
            isStoreLoaded = true
            storeLoadError = nil
        } else {
            isStoreLoaded = false
            storeLoadError = loadError
            if let storeURL, let loadError {
                print("[PipelineHistoryStore] Preserving unloadable history store at \(storeURL.path): \(loadError.localizedDescription)")
            }
        }
    }

    func loadAllHistory() throws -> [PipelineHistoryItem] {
        try requireStore()
        var result: [PipelineHistoryItem] = []
        var thrownError: Error?
        container.viewContext.performAndWait {
            do {
                try failIfInjected(.historyFetch, operation: "load")
                let request = pipelineHistoryRequest()
                request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: false)]
                let entities = try container.viewContext.fetch(request)
                result = entities.compactMap(Self.makeHistoryItem(from:))
            } catch {
                thrownError = typed(error, operation: "load")
            }
        }
        if let thrownError { throw thrownError }
        return result
    }

    func append(_ item: PipelineHistoryItem, maxCount: Int) throws -> [String] {
        try requireStore()
        try Self.validateSensitiveText(in: item)
        var removedAudioFileNames: [String] = []
        var thrownError: Error?
        container.viewContext.performAndWait {
            do {
                try failIfInjected(.mutationFetch, operation: "append")
                let duplicateRequest = pipelineHistoryRequest()
                duplicateRequest.predicate = NSPredicate(format: "id == %@", item.id as CVarArg)
                guard try container.viewContext.fetch(duplicateRequest).isEmpty else {
                    throw PipelineHistoryStoreError.duplicateIdentifier
                }
                insert(item, into: container.viewContext)

                let request = pipelineHistoryRequest()
                request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: false)]
                let entities = try container.viewContext.fetch(request)
                let keepCount = max(0, maxCount)
                if entities.count > keepCount {
                    let dropped = entities[keepCount...]
                    removedAudioFileNames = dropped.compactMap(\.audioFileName)
                    for entity in dropped {
                        container.viewContext.delete(entity)
                    }
                }
                try saveContext()
            } catch {
                container.viewContext.rollback()
                thrownError = typed(error, operation: "append")
            }
        }
        if let thrownError { throw thrownError }
        return removedAudioFileNames
    }

    func update(_ item: PipelineHistoryItem) throws {
        try requireStore()
        try Self.validateSensitiveText(in: item)

        var thrownError: Error?
        container.viewContext.performAndWait {
            do {
                try failIfInjected(.mutationFetch, operation: "update")
                let request = pipelineHistoryRequest()
                request.predicate = NSPredicate(format: "id == %@", item.id as CVarArg)
                guard let entity = try container.viewContext.fetch(request).first else {
                    throw PipelineHistoryStoreError.historyEntryNotFound
                }
                entity.intent = item.intent.rawValue
                entity.selectedText = item.selectedText
                entity.capturedSelection = item.capturedSelection
                entity.rawTranscript = item.rawTranscript
                entity.postProcessedTranscript = item.postProcessedTranscript
                entity.postProcessingPrompt = item.postProcessingPrompt
                entity.systemPrompt = item.systemPrompt
                entity.contextSystemPrompt = item.contextSystemPrompt
                entity.postProcessingStatus = item.postProcessingStatus
                entity.debugStatus = item.debugStatus
                entity.contextAppName = item.contextAppName
                entity.contextBundleIdentifier = item.contextBundleIdentifier
                entity.contextWindowTitle = item.contextWindowTitle
                try saveContext()
            } catch {
                thrownError = typed(error, operation: "update")
            }
        }
        if let thrownError { throw thrownError }
    }

    func delete(id: UUID) throws -> String? {
        try requireStore()

        var deletedAudioFileName: String?
        var thrownError: Error?
        container.viewContext.performAndWait {
            do {
                try failIfInjected(.mutationFetch, operation: "delete")
                let request = pipelineHistoryRequest()
                request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
                guard let entity = try container.viewContext.fetch(request).first else { return }
                deletedAudioFileName = entity.audioFileName
                container.viewContext.delete(entity)
                try saveContext()
            } catch {
                thrownError = typed(error, operation: "delete")
            }
        }
        if let thrownError { throw thrownError }
        return deletedAudioFileName
    }

    func clearAll() throws -> [String] {
        try deleteAll(operationName: "clear")
    }

    private func deleteAll(operationName: String) throws -> [String] {
        try requireStore()

        var audioFileNames: [String] = []
        var thrownError: Error?
        container.viewContext.performAndWait {
            do {
                try failIfInjected(.mutationFetch, operation: operationName)
                let request = pipelineHistoryRequest()
                request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: false)]
                let entities = try container.viewContext.fetch(request)
                audioFileNames = entities.compactMap(\.audioFileName)
                for entity in entities {
                    container.viewContext.delete(entity)
                }
                try saveContext()
            } catch {
                thrownError = typed(error, operation: operationName)
            }
        }
        if let thrownError { throw thrownError }
        return audioFileNames
    }

    func trim(to maxCount: Int) throws -> [String] {
        try requireStore()
        guard maxCount > 0 else {
            let audioFileNames = try deleteAll(operationName: "trim")
            return audioFileNames
        }

        var audioFileNames: [String] = []
        var thrownError: Error?
        container.viewContext.performAndWait {
            do {
                try failIfInjected(.mutationFetch, operation: "trim")
                let request = pipelineHistoryRequest()
                request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: false)]
                let entities = try container.viewContext.fetch(request)
                guard entities.count > maxCount else { return }
                let dropped = entities[maxCount...]
                audioFileNames = dropped.compactMap(\.audioFileName)
                for entity in dropped {
                    container.viewContext.delete(entity)
                }
                try saveContext()
            } catch {
                thrownError = typed(error, operation: "trim")
            }
        }
        if let thrownError { throw thrownError }
        return audioFileNames
    }

    private func insert(_ item: PipelineHistoryItem, into context: NSManagedObjectContext) {
        let entity = PipelineHistoryEntry(context: context)
        entity.id = item.id
        entity.intent = item.intent.rawValue
        entity.selectedText = item.selectedText
        entity.capturedSelection = item.capturedSelection
        entity.timestamp = item.timestamp
        entity.rawTranscript = item.rawTranscript
        entity.postProcessedTranscript = item.postProcessedTranscript
        entity.postProcessingPrompt = item.postProcessingPrompt
        entity.systemPrompt = item.systemPrompt
        entity.contextSummary = item.contextSummary
        entity.contextSystemPrompt = item.contextSystemPrompt
        entity.contextPrompt = item.contextPrompt
        entity.contextScreenshotDataURL = item.contextScreenshotDataURL
        entity.contextScreenshotStatus = item.contextScreenshotStatus
        entity.postProcessingStatus = item.postProcessingStatus
        entity.debugStatus = item.debugStatus
        entity.customVocabulary = item.customVocabulary
        entity.audioFileName = item.audioFileName
        entity.contextAppName = item.contextAppName
        entity.contextBundleIdentifier = item.contextBundleIdentifier
        entity.contextWindowTitle = item.contextWindowTitle
    }

    private static func validateSensitiveText(in item: PipelineHistoryItem) throws {
        if let selectedText = item.selectedText,
           !ContextTextPolicy.isValidEditSelection(selectedText) {
            throw PipelineHistoryStoreError.selectedTextTooLarge
        }
        if let capturedSelection = item.capturedSelection,
           capturedSelection.utf8.count > ContextTextPolicy.contextSelectionMaximumUTF8Bytes {
            throw PipelineHistoryStoreError.capturedSelectionTooLarge
        }
    }

    private func saveContext() throws {
        guard container.viewContext.hasChanges else { return }
        do {
            try failIfInjected(.save, operation: "save")
            try container.viewContext.save()
        } catch {
            container.viewContext.rollback()
            throw typed(error, operation: "save")
        }
    }

    private func requireStore() throws {
        guard isStoreLoaded else {
            throw PipelineHistoryStoreError.storeUnavailable(
                storeLoadError?.localizedDescription ?? "persistent store failed to load"
            )
        }
    }

    private func failIfInjected(_ operation: Operation, operation name: String) throws {
        guard let error = failureProvider(operation) else { return }
        throw PipelineHistoryStoreError.operationFailed(
            operation: name,
            message: error.localizedDescription
        )
    }

    private func typed(_ error: Error, operation: String) -> Error {
        if error is PipelineHistoryStoreError {
            return error
        }
        return PipelineHistoryStoreError.operationFailed(
            operation: operation,
            message: error.localizedDescription
        )
    }

    private func pipelineHistoryRequest() -> NSFetchRequest<PipelineHistoryEntry> {
        NSFetchRequest<PipelineHistoryEntry>(entityName: "PipelineHistoryEntry")
    }

    // Safe: loadPersistentStores calls back on a private queue, not the calling thread.
    private static func loadPersistentStoresSynchronously(container: NSPersistentContainer) -> Error? {
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var capturedError: Error?
        var remainingCompletions = max(1, container.persistentStoreDescriptions.count)

        container.loadPersistentStores { _, error in
            lock.lock()
            if capturedError == nil, let error {
                capturedError = error
            }
            remainingCompletions -= 1
            let shouldSignal = remainingCompletions <= 0
            lock.unlock()

            if shouldSignal {
                semaphore.signal()
            }
        }

        semaphore.wait()
        return capturedError
    }

    private static func makeHistoryItem(from entity: PipelineHistoryEntry) -> PipelineHistoryItem {
        PipelineHistoryItem(
            intent: PipelineHistoryItemIntent(rawValue: entity.intent ?? "") ?? .dictation,
            selectedText: entity.selectedText,
            capturedSelection: entity.capturedSelection,
            id: entity.id,
            timestamp: entity.timestamp ?? Date(),
            rawTranscript: entity.rawTranscript ?? "",
            postProcessedTranscript: entity.postProcessedTranscript ?? "",
            postProcessingPrompt: entity.postProcessingPrompt,
            systemPrompt: entity.systemPrompt,
            contextSummary: entity.contextSummary ?? "",
            contextSystemPrompt: entity.contextSystemPrompt,
            contextPrompt: entity.contextPrompt,
            contextScreenshotDataURL: entity.contextScreenshotDataURL,
            contextScreenshotStatus: entity.contextScreenshotStatus ?? "available (image)",
            postProcessingStatus: entity.postProcessingStatus ?? "",
            debugStatus: entity.debugStatus ?? "",
            customVocabulary: entity.customVocabulary ?? "",
            audioFileName: entity.audioFileName,
            contextAppName: entity.contextAppName,
            contextBundleIdentifier: entity.contextBundleIdentifier,
            contextWindowTitle: entity.contextWindowTitle
        )
    }

    private static func makeModel() -> NSManagedObjectModel {
        let model = NSManagedObjectModel()

        let entity = NSEntityDescription()
        entity.name = "PipelineHistoryEntry"
        entity.managedObjectClassName = NSStringFromClass(PipelineHistoryEntry.self)

        entity.properties = [
            makeAttribute(name: "intent", type: .stringAttributeType, isOptional: true, defaultValue: "dictation"),
            makeAttribute(name: "selectedText", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "capturedSelection", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "id", type: .UUIDAttributeType, isOptional: false),
            makeAttribute(name: "timestamp", type: .dateAttributeType, isOptional: false),
            makeAttribute(name: "rawTranscript", type: .stringAttributeType, isOptional: false),
            makeAttribute(name: "postProcessedTranscript", type: .stringAttributeType, isOptional: false),
            makeAttribute(name: "postProcessingPrompt", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "systemPrompt", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "contextSummary", type: .stringAttributeType, isOptional: false),
            makeAttribute(name: "contextSystemPrompt", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "contextPrompt", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "contextScreenshotDataURL", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "contextScreenshotStatus", type: .stringAttributeType, isOptional: false),
            makeAttribute(name: "postProcessingStatus", type: .stringAttributeType, isOptional: false),
            makeAttribute(name: "debugStatus", type: .stringAttributeType, isOptional: false),
            makeAttribute(name: "customVocabulary", type: .stringAttributeType, isOptional: false),
            makeAttribute(name: "audioFileName", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "contextAppName", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "contextBundleIdentifier", type: .stringAttributeType, isOptional: true),
            makeAttribute(name: "contextWindowTitle", type: .stringAttributeType, isOptional: true)
        ]

        model.entities = [entity]
        return model
    }

    private static func makeAttribute(
        name: String,
        type: NSAttributeType,
        isOptional: Bool,
        defaultValue: Any? = nil
    ) -> NSAttributeDescription {
        let attribute = NSAttributeDescription()
        attribute.name = name
        attribute.attributeType = type
        attribute.isOptional = isOptional
        attribute.defaultValue = defaultValue
        return attribute
    }
}

@objc(PipelineHistoryEntry)
final class PipelineHistoryEntry: NSManagedObject {
    @NSManaged var id: UUID
    @NSManaged var intent: String?
    @NSManaged var selectedText: String?
    @NSManaged var capturedSelection: String?
    @NSManaged var timestamp: Date?
    @NSManaged var rawTranscript: String?
    @NSManaged var postProcessedTranscript: String?
    @NSManaged var postProcessingPrompt: String?
    @NSManaged var systemPrompt: String?
    @NSManaged var contextSummary: String?
    @NSManaged var contextSystemPrompt: String?
    @NSManaged var contextPrompt: String?
    @NSManaged var contextScreenshotDataURL: String?
    @NSManaged var contextScreenshotStatus: String?
    @NSManaged var postProcessingStatus: String?
    @NSManaged var debugStatus: String?
    @NSManaged var customVocabulary: String?
    @NSManaged var audioFileName: String?
    @NSManaged var contextAppName: String?
    @NSManaged var contextBundleIdentifier: String?
    @NSManaged var contextWindowTitle: String?
}
