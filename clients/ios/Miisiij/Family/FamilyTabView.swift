import SwiftUI

/// The Family tab: the person's groups with who is in them and each group's code. With no group
/// yet, two large ways in: scan someone's family code, or start a family.
struct FamilyTabView: View {
    let onScan: () -> Void
    let onStartFamily: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(AppRouter.self) private var router

    private var groups: [ConversationView] {
        model.conversations.filter { $0.isGroup && !$0.left }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 10) {
                    Text("Family")
                        .miiType(.screenTitle)
                        .foregroundStyle(Theme.Ink.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    CircleButton(systemImage: "qrcode.viewfinder", label: "Scan a code", action: onScan)
                }
                StatusArea().padding(.horizontal, -16)
                if groups.isEmpty {
                    startActions
                } else {
                    ForEach(groups) { group in
                        groupCard(group)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    // MARK: No group yet

    private var startActions: some View {
        VStack(spacing: 12) {
            Text("Everyone in a family group joins by scanning one code, shown on a phone that is already in it.")
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)
            bigAction(title: "Scan a family code", subtitle: "Join a family someone already started.",
                      icon: "qrcode.viewfinder", action: onScan)
            bigAction(title: "Start a family", subtitle: "Start the group, then show its code to the others.",
                      icon: "house.fill", action: onStartFamily)
        }
    }

    private func bigAction(title: String, subtitle: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(Theme.Ink.primary)
                    .frame(width: 56, height: 56)
                    .miiSurface(.outlined, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(Theme.Font.headline)
                        .foregroundStyle(Theme.Ink.primary)
                    Text(subtitle)
                        .font(Theme.Font.secondary)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.Ink.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
            .miiCardBackground()
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(PressScaleStyle(scale: 0.98))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }

    // MARK: A group

    private func groupCard(_ group: ConversationView) -> some View {
        let members = group.members.sorted { lhs, rhs in
            if lhs.me != rhs.me { return !lhs.me }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return VStack(alignment: .leading, spacing: 14) {
            Button {
                router.open(.conversation(group.id))
            } label: {
                HStack(spacing: 14) {
                    ConversationAvatar(conversation: group, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.title)
                            .miiType(.listName)
                            .foregroundStyle(Theme.Ink.primary)
                        Text(group.members.count == 1 ? "Only you so far" : "\(group.members.count) people")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.Ink.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(group.title). \(group.members.count) people")
            .accessibilityHint("Opens the group's messages.")

            Hairline()

            VStack(alignment: .leading, spacing: 10) {
                ForEach(members, id: \.userID) { member in
                    HStack(spacing: 12) {
                        Avatar(seed: member.userID, name: member.name, size: 32)
                        Text(member.me ? "\(member.name) (you)" : member.name)
                            .font(Theme.Font.body)
                            .foregroundStyle(Theme.Ink.primary)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            Button {
                router.open(.groupCode(group.id))
            } label: {
                Label(FamilyWording.isFamily(group.title) ? "Show the family code" : "Show the group code",
                      systemImage: "qrcode")
            }
            .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
            .padding(.top, 2)
        }
        .padding(16)
        .miiCardBackground()
    }
}
