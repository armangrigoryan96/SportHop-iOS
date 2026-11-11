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
            initials: String(name.prefix(1)),
            image: photoID.flatMap { session.photos.images[$0] }.map(Image.init))], size: size)
            .task(id: photoID) {
                if let photoID { await session.photos.load(photoID) }
            }
    }
}
