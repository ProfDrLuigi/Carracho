# Carracho 1.1.14

Carracho **Client 1.1.14 (build 25)** improves file operations, unread badges, saved server connections and the transfer list. This Client release requires **macOS 12 or newer**. The current published Server remains **1.1.8 (build 19)**.

## Highlights

- Files shows progress while a delete request moves items to the server Trash and reports the outcome.
- Press Space for Quick View or Command-I for Information on a selected file or folder.
- Opening a conversation clears its unread badges across the sessions shown together in Message Center.
- News adds a **Mark All Read** button and Transfers adds **Clean Up** to the header.
- Automatic server connections can start while Carracho is in the background. Switching between connected bookmarks reuses their saved presentation.
- Active uploads and downloads may run longer than 30 minutes. The time limit now applies to inactivity.

## Carracho Client 1.1.14

### File deletion and server Trash

The Files browser shows when items are being moved to server Trash and gives the server time to finish a cross-filesystem copy before reporting failure. Successful deletes update the directory tree and search results. A confirmed batch remains associated with the original server when you switch bookmarks.

The native Linux Server source also moves long Trash operations out of the control request loop. Other requests can be answered while a file is being copied. This part takes effect when the server is updated with a build containing the fix.

### Quick View and Information shortcuts

In Files, press **Space** with a single item selected. Carracho previews supported small files, shows file information for other files, and lists the first entries of a folder without downloading it. Press **Command-I** to open the existing Information sheet for either a file or a folder.

### Unread badges in Message Center and News

Opening a conversation clears the unread badge for all its displayed sessions, including grouped guest history. Sidebar and Dock badges update with the conversation list. News has a **Mark All Read** button that saves the current counts across categories on the active server. Later posts can still create unread badges.

### Automatic connections and bookmark switching

Bookmarks configured to connect at launch can start without waiting for the main window to appear. Carracho keeps automatic reconnection work scheduled while the app is in the background. Switching between connected bookmarks restores the cached session without loading its password or drawing an empty workspace first.

### Transfer list cleanup and long-running transfers

**Clean Up** in the Transfers header removes successfully completed entries from the list. Active, queued, paused and recoverable transfers remain available. Uploads and downloads continue beyond 30 minutes as long as data is moving. Carracho closes the transfer after 30 minutes of inactivity.

## Carracho Server 1.1.8

### Send exact 64-bit sizes to modern clients

The macOS Server and native Linux Server now send exact file sizes in modern-only metadata for directory listings and file information replies. Previously, both Server implementations clamped these values to the historical 32-bit maximum of 4,294,967,295 bytes even for modern connections. Large-file sizes are now retained before encoding, and each directory page carries one 64-bit value for each entry.

The Classic packed records remain unchanged and retain their historical 32-bit size field. Extra size metadata is sent only to modern connections. This also works when Legacy compatibility is enabled on the Server; enabling compatibility does not limit modern peers to Classic file sizes.

### Preserve full sizes in filesystem and indexed searches

Modern file searches can opt into 64-bit result records. Both Server implementations retain full sizes during filesystem searches and resolve saturated 32-bit sizes from existing search indexes against the current file metadata. Existing indexes therefore support the correction without a database schema migration or a mandatory index rebuild.

The extended search format is sent only after a modern Client requests it. Classic clients and earlier modern clients continue to receive the original record format. Regression checks cover the 4 GiB boundary, larger sizes, pagination, malformed metadata, folder item counts, filesystem searches, indexed searches and complete modern/Legacy Client connections to both Server implementations.

## Compatibility notes

- Client 1.1.14 (build 25) requires macOS 12 or later and supports modern and Classic connections.
- The published Server is 1.1.8 (build 19). The Linux Trash change is available in the source for the next Server build.

[Previous release notes for Carracho 1.1.12](README_1.1.12.md).
