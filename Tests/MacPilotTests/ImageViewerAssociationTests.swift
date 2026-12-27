import Foundation
import Testing
import UniformTypeIdentifiers
@testable import MacPilot

@MainActor
struct ImageViewerAssociationTests {
    @MainActor
    private final class Workspace {
        // Match the model's canonical form: macOS 15 keeps the directory slash
        // on an unresolved URL, so comparing raw fixture URLs is not stable.
        let macPilot = URL(filePath: "/MacPilot.app", directoryHint: .isDirectory)
            .standardizedFileURL.resolvingSymlinksInPath()
        let preview = URL(filePath: "/Preview.app", directoryHint: .isDirectory)
            .standardizedFileURL.resolvingSymlinksInPath()
        var defaults: [UTType: URL] = [:]
        var writes: [(app: URL, type: UTType)] = []
        var apply: ((URL, UTType) async throws -> Void)?

        var system: ImageViewerAssociationSystem {
            ImageViewerAssociationSystem(
                defaultApplication: { self.defaults[$0] },
                applications: { _ in [self.preview, self.macPilot, self.preview] },
                setDefaultApplication: { app, type in
                    self.writes.append((app, type))
                    if let apply = self.apply { try await apply(app, type) }
                    else { self.defaults[type] = app }
                },
                macPilotURL: macPilot
            )
        }
    }

    private let formats = [
        ImageViewerAssociationFormat(type: .jpeg, extensions: ["jpg", "jpeg"]),
        ImageViewerAssociationFormat(type: .png, extensions: ["png"])
    ]

    @Test func catalogGroupsAliasesAndRejectsGenericOrUnknownTypes() {
        let catalog = ImageViewerAssociationFormat.catalog(["jpg", "jpeg", "png", "image", "raw", "bin", "unknown"]) {
            switch $0 {
            case "jpg", "jpeg": .jpeg
            case "png": .png
            case "image": .image
            case "raw": .rawImage
            case "bin": .data
            default: nil
            }
        }
        #expect(catalog.map(\.title) == ["JPG / JPEG", "PNG"])
        #expect(ImageViewerAssociationFormat.supported.contains { $0.type == .pdf })
    }

    @Test func refreshingIsReadOnlyAndOneExplicitChoiceChangesOnlyItsType() async throws {
        let workspace = Workspace()
        workspace.defaults = [.jpeg: workspace.preview, .png: workspace.preview]
        let associations = ImageViewerAssociations(formats: formats, system: workspace.system)
        #expect(associations.rows.isEmpty)
        associations.refresh()
        let jpeg = try #require(associations.rows.first)
        #expect(jpeg.current == workspace.preview)
        #expect(jpeg.choices == [workspace.macPilot, workspace.preview])
        #expect(workspace.writes.isEmpty)
        await associations.change(jpeg.id, to: URL(filePath: "/Unknown.app"))
        await associations.change(jpeg.id, to: workspace.preview)
        #expect(workspace.writes.isEmpty)

        await associations.change(jpeg.id, to: workspace.macPilot)
        #expect(workspace.writes.map(\.type) == [.jpeg])
        #expect(associations.rows.map(\.current) == [workspace.macPilot, workspace.preview])
        #expect(associations.notices[jpeg.id] == .changed)

        await associations.change(jpeg.id, to: workspace.preview)
        #expect(workspace.writes.map(\.type) == [.jpeg, .jpeg])
        #expect(associations.rows.map(\.current) == [workspace.preview, workspace.preview])
    }

    @Test func cancellationAndUnconfirmedChangesDoNotReportSuccess() async {
        let workspace = Workspace()
        workspace.defaults[.jpeg] = workspace.preview
        let associations = ImageViewerAssociations(formats: formats, system: workspace.system)
        associations.refresh()
        let jpeg = UTType.jpeg.identifier
        workspace.apply = { _, _ in throw CancellationError() }
        await associations.change(jpeg, to: workspace.macPilot)
        #expect(associations.notices[jpeg] == .cancelled)
        #expect(associations.rows.first?.current == workspace.preview)

        workspace.apply = { _, _ in }
        await associations.change(jpeg, to: workspace.macPilot)
        #expect(associations.notices[jpeg] == .unchanged)
        #expect(!associations.isApplying)
        #expect(associations.rows.first?.current == workspace.preview)
    }

    @Test func aSecondFormatCannotStartWhileSystemConsentIsPending() async {
        let workspace = Workspace()
        workspace.defaults = [.jpeg: workspace.preview, .png: workspace.preview]
        let associations = ImageViewerAssociations(formats: formats, system: workspace.system)
        workspace.apply = { app, type in
            #expect(associations.isApplying)
            await associations.change(UTType.png.identifier, to: app)
            workspace.defaults[type] = app
        }
        defer { workspace.apply = nil }
        associations.refresh()
        await associations.change(UTType.jpeg.identifier, to: workspace.macPilot)
        #expect(workspace.writes.map(\.type) == [.jpeg])
        #expect(associations.rows.map(\.current) == [workspace.macPilot, workspace.preview])
    }

    @Test func selectingFormatsIsReadOnlyAndAppliesOnlyCheckedTypesInDisplayOrder() async {
        let workspace = Workspace()
        workspace.defaults = [.jpeg: workspace.preview, .pdf: workspace.preview]
        let associations = ImageViewerAssociations(
            formats: formats + [.init(type: .pdf, extensions: ["pdf"])], system: workspace.system
        )
        associations.refresh()
        associations.setAllSelected(true)
        #expect(associations.selectedIDs.count == 3)
        associations.setAllSelected(false)
        await associations.applySelection()
        let jpeg = UTType.jpeg.identifier
        let png = UTType.png.identifier
        associations.setSelected(true, for: png)
        associations.setSelected(true, for: jpeg)
        associations.setSelected(true, for: UTType.image.identifier)
        associations.refresh()
        #expect(associations.selectedIDs == [jpeg, png])
        #expect(workspace.writes.isEmpty)

        await associations.applySelection()
        #expect(workspace.writes.map(\.type) == [.jpeg, .png])
        #expect(workspace.writes.allSatisfy { $0.app == workspace.macPilot })
        #expect(associations.rows.map(\.current) == [workspace.macPilot, workspace.macPilot, workspace.preview])
        #expect(associations.selectedIDs.isEmpty)
        #expect(associations.notices == [jpeg: .changed, png: .changed])
        associations.setAllSelected(true)
        #expect(associations.selectedIDs == [UTType.pdf.identifier])
    }

    @Test func batchExcludesReentryAndRechecksEachDefaultAfterSystemConsent() async {
        let workspace = Workspace()
        let associations = ImageViewerAssociations(formats: formats, system: workspace.system)
        associations.refresh()
        associations.setAllSelected(true)
        workspace.apply = { app, type in
            #expect(associations.isApplying)
            associations.setAllSelected(false)
            associations.setSelected(false, for: UTType.png.identifier)
            #expect(associations.selectedIDs.count == 2)
            await associations.change(UTType.png.identifier, to: app)
            await associations.applySelection()
            workspace.defaults[type] = app
            workspace.defaults[.png] = app
        }
        defer { workspace.apply = nil }

        await associations.applySelection()
        #expect(workspace.writes.map(\.type) == [.jpeg])
        #expect(associations.rows.map(\.current) == [workspace.macPilot, workspace.macPilot])
        #expect(associations.selectedIDs.isEmpty)
        #expect(!associations.isApplying)
    }

    @Test func failedAndUnconfirmedFormatsStaySelectedForRetry() async {
        let workspace = Workspace()
        let associations = ImageViewerAssociations(formats: formats, system: workspace.system)
        associations.refresh()
        associations.setAllSelected(true)
        workspace.apply = { _, type in
            if type == .jpeg { throw CocoaError(.fileWriteNoPermission) }
        }

        await associations.applySelection()
        #expect(workspace.writes.map(\.type) == [.jpeg, .png])
        guard case .failed = associations.notices[UTType.jpeg.identifier] else {
            Issue.record("A failed association must report the error")
            return
        }
        #expect(associations.notices[UTType.png.identifier] == .unchanged)
        #expect(associations.selectedIDs == [UTType.jpeg.identifier, UTType.png.identifier])
        workspace.defaults[.png] = workspace.macPilot
        associations.refresh()
        #expect(associations.selectedIDs == [UTType.jpeg.identifier])
    }

    @Test(arguments: [false, true])
    func cancellingConsentOrLeavingThePageStopsTheRemainingRequests(leavePage: Bool) async {
        let workspace = Workspace()
        let associations = ImageViewerAssociations(formats: formats, system: workspace.system)
        associations.refresh()
        associations.setAllSelected(true)
        workspace.apply = { app, type in
            if !leavePage { throw CocoaError(.userCancelled) }
            workspace.defaults[type] = app
            withUnsafeCurrentTask { $0?.cancel() }
        }
        defer { workspace.apply = nil }

        await Task { await associations.applySelection() }.value
        #expect(workspace.writes.map(\.type) == [.jpeg])
        #expect(associations.notices[UTType.jpeg.identifier] == (leavePage ? .changed : .cancelled))
        #expect(associations.selectedIDs.contains(UTType.png.identifier))
        #expect(associations.selectedIDs.contains(UTType.jpeg.identifier) == !leavePage)
        #expect(!associations.isApplying)
    }
}
