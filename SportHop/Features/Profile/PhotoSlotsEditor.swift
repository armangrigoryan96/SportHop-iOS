import PhotosUI
import SwiftUI

/// The three profile photo slots: add from the library or camera, replace, make main, delete.
/// Slot 1 is the avatar. Used in onboarding and in Edit profile.
struct PhotoSlotsEditor: View {
    @Environment(AuthSession.self) private var session
    let photos: [Me.Photo]

    @State private var activeSlot: Int?
    @State private var busySlot: Int?
    @State private var showsSourceDialog = false
    @State private var showsLibrary = false
    @State private var showsCamera = false
    @State private var pickedItem: PhotosPickerItem?
    @State private var error: LocalizedStringKey?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            HStack(spacing: Theme.Spacing.small) {
                ForEach(1...3, id: \.self) { slot in
                    let photo = photos.first { $0.slot == slot }
                    Button {
                        activeSlot = slot
                        showsSourceDialog = true
                    } label: {
                        PhotoSlotView(photo: photo, isBusy: busySlot == slot, isMain: slot == 1)
                    }
                    .buttonStyle(.plain)
                    .disabled(busySlot != nil)
                    .accessibilityLabel(photo == nil ? Text("Add photo \(slot)") : Text("Photo \(slot)"))
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.error)
            }
        }
        .confirmationDialog("Photo", isPresented: $showsSourceDialog, titleVisibility: .hidden) {
            Button(activePhoto == nil ? "Choose from library" : "Replace from library") { showsLibrary = true }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Take photo") { showsCamera = true }
            }
            if let photo = activePhoto {
                if photo.slot != 1 {
                    Button("Make main photo") { run { try await session.makeMainPhoto(id: photo.id) } }
                }
                Button("Delete photo", role: .destructive) { run { try await session.deletePhoto(id: photo.id) } }
            }
        }
        .photosPicker(isPresented: $showsLibrary, selection: $pickedItem, matching: .images)
        .onChange(of: pickedItem) { _, item in
            guard let item, let slot = activeSlot else { return }
            pickedItem = nil
            upload(slot: slot) { try await item.loadTransferable(type: Data.self) }
        }
        .fullScreenCover(isPresented: $showsCamera) {
            CameraPicker { image in
                guard let slot = activeSlot else { return }
                upload(slot: slot) { image.jpegData(compressionQuality: 0.95) }
            }
            .ignoresSafeArea()
        }
    }

    private var activePhoto: Me.Photo? {
        photos.first { $0.slot == activeSlot }
    }

    private func upload(slot: Int, data load: @escaping () async throws -> Data?) {
        busySlot = slot
        error = nil
        Task {
            defer { busySlot = nil }
            do {
                guard let data = try await load() else { throw PhotoEncoder.Failure.unreadable }
                let jpeg = try PhotoEncoder.jpeg(from: data)
                try await session.uploadPhoto(jpeg, slot: slot)
                if let id = session.me?.photos.first(where: { $0.slot == slot })?.id, let image = UIImage(data: jpeg) {
                    session.photos.remember(image, for: id)
                }
            } catch {
                self.error = Self.message(for: error)
            }
        }
    }

    private func run(_ operation: @escaping () async throws -> Void) {
        busySlot = activeSlot
        error = nil
        Task {
            defer { busySlot = nil }
            do {
                try await operation()
            } catch {
                self.error = Self.message(for: error)
            }
        }
    }

    static func message(for error: Error) -> LocalizedStringKey? {
        switch error {
        case PhotoEncoder.Failure.tooLarge: "This photo is larger than 10 MB. Choose a smaller one."
        case PhotoEncoder.Failure.unreadable, APIError.validation("INVALID_IMAGE", _):
            "This photo can't be used. Try another one."
        case APIError.rateLimited: "Too many uploads. Try again in an hour."
        default: AuthMessages.message(for: error)
        }
    }
}

/// One slot: the photo, a plus, or a spinner while uploading.
struct PhotoSlotView: View {
    @Environment(AuthSession.self) private var session
    let photo: Me.Photo?
    var isBusy = false
    var isMain = false

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.control)
            .fill(Theme.Colors.secondary)
            .aspectRatio(3 / 4, contentMode: .fit)
            .overlay {
                if let photo, let image = session.photos.image(photo.id, .full) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else if photo == nil {
                    Image(systemName: "plus")
                        .font(.title2)
                        .foregroundStyle(Theme.Colors.primary)
                } else if let photo, session.photos.hasFailed(photo.id, .full) {
                    Image(systemName: "photo")
                        .font(.title2)
                        .foregroundStyle(Theme.Colors.textMuted)
                        .accessibilityLabel(Text("Photo unavailable"))
                }
            }
            .overlay {
                if isBusy || (photo.map { session.photos.image($0.id, .full) == nil && !session.photos.hasFailed($0.id, .full) } ?? false) {
                    ProgressView()
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let status {
                    Text(status)
                        .font(Theme.Fonts.caption.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, Theme.Spacing.small)
                        .padding(.vertical, Theme.Spacing.tiny)
                        .background(.thinMaterial, in: Capsule())
                        .padding(Theme.Spacing.tiny)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
            .task(id: photo?.id) {
                if let id = photo?.id { await session.photos.load(id, .full) }
            }
    }

    private var status: LocalizedStringKey? {
        switch photo?.reviewStatus {
        case .pending: "In review"
        case .rejected: "Not approved"
        case .approved: isMain ? "Main" : nil
        case nil: nil
        }
    }
}

/// System camera. Returns the taken photo; the encoder then resizes it and drops metadata.
struct CameraPicker: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let onPick: (UIImage) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker

        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onPick(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}
