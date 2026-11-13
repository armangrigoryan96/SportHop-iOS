import SwiftUI

/// Round member photo, or initials while there is none.
struct MemberAvatar: View {
    let photoID: String?
    let name: String
    var size: CGFloat = 40
    @Environment(AuthSession.self) private var session

    var body: some View {
        AvatarStack(avatars: [AvatarItem(
            id: photoID ?? name,
            initials: name.trimmingCharacters(in: .whitespaces).prefix(1).uppercased(),
            image: photoID.flatMap { session.photos.image($0, .thumbnail) }.map(Image.init))], size: size)
            .task(id: photoID) {
                if let photoID { await session.photos.load(photoID, .thumbnail) }
            }
    }
}
