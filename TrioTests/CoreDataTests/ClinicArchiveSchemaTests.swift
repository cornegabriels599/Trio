import CoreData
import Testing

@testable import Trio

@Suite("Clinic Archive Schema", .serialized) struct ClinicArchiveSchemaTests {
    @Test("Archive allowlist matches the active model and supports full history reads")
    func fullHistoryReads() async throws {
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        try await context.perform {
            let model = try #require(context.persistentStoreCoordinator?.managedObjectModel)
            #expect(ClinicArchive.columns["StatsData"] == nil)
            for (kind, fields) in ClinicArchive.columns {
                let entity = try #require(model.entitiesByName[kind])
                #expect(fields.allSatisfy { entity.propertiesByName[$0] != nil })
                let ids = try ClinicArchive.objectIDs(context, kind: kind, since: nil)
                #expect(ids.isEmpty)
                context.reset()
            }
        }
    }

    @Test("An absent entity returns a recoverable Swift error instead of crashing")
    func missingEntity() async throws {
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        await context.perform {
            do {
                _ = try ClinicArchive.objectIDs(context, kind: "StatsData", since: nil)
                Issue.record("Expected an unavailable-entity error")
            } catch {
                #expect(error as? ClinicArchive.SchemaError == .missingEntity("StatsData"))
            }
        }
    }

    @Test("An uninitialized context does not execute an archive fetch")
    func unavailableStore() async {
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        await context.perform {
            do {
                _ = try ClinicArchive.objectIDs(context, kind: "ContactImageEntryStored", since: nil)
                Issue.record("Expected an unavailable-store error")
            } catch {
                #expect(error as? ClinicArchive.SchemaError == .storeUnavailable)
            }
        }
    }
}
