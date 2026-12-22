# config — builds rmpc's config.ron: the layout, the tabs and the key binds.
# The caller passes the MPD `address` (host:port).
{ address, lib }:

let
in
''
  #![enable(implicit_some)]
  #![enable(unwrap_newtypes)]
  #![enable(unwrap_variant_newtypes)]
  (
      address: "${address}",
      password: None,
      cache_dir: None,
      theme: Some("main"),
      volume_step: 5,
      max_fps: 30,
      scrolloff: 0,
      wrap_navigation: false,
      enable_mouse: true,
      scroll_amount: 1,
      status_update_interval_ms: Some(1000),
      select_current_song_on_change: false,
      center_current_song_on_change: false,
      layout: Split(
          direction: Vertical,
          panes: [
              (size: "3", pane: Pane(Tabs)),
              (size: "100%", pane: Pane(TabContent)),
              (size: "1", pane: Pane(ProgressBar)),
              (size: "3", pane: Pane(Header)),
          ],
      ),
      keybinds: (
          global: {
              // Navigation
              "<A-k>": NextTab,  // Next tab
              "<A-j>": PreviousTab,  // Previous tab
              "<A-o>": SwitchToTab("Search"),  // Go to search tab

              // Playback
              "<A-i>": NextTrack,  // Next track
              "<A-y>": PreviousTrack,  // Previous track
              "<A-S-y>": SeekBack,  // Seek backward
              "<A-S-i>": SeekForward,  // Seek forward
              "<A-u>": TogglePause,  // Pause/resume
              "<A-1>": ToggleRepeat,  // Toggle repeat
              "<A-4>": ToggleSingle,  // Toggle single
              "<A-2>": ToggleRandom,  // Toggle random
              "<A-3>": ToggleConsume,  // Toggle consume

              // Database
              "<A-S-r>": Update,  // Update Music Library
              "<A-R>": Rescan,  // Rescan Music Library
          },
          navigation: {
              // Selection
              "<V>": Select,  // Select item under cursor (repeat on other rows to add more)

              // Queue
              "<r>": AddOptions(kind: Action(all: false, autoplay: First, position: Replace)),  // Replace queue with item under cursor
              "<A-a>": Save(),  // Add item under cursor to a playlist
          },
      ),
            tabs: [
          (
              name: "Search",
              borders: "ALL",
              border_symbols: Rounded,
              pane: Split(
                  size: "100%",
                  direction: Vertical,
                  panes: [(pane: Pane(Search), size: "100%", borders: "ALL", border_symbols: Rounded)],
              )
          ),
          (
              name: "Queue",
              pane: Split(
                  direction: Horizontal,
                  panes: [
                      (
                          size: "35%",
                          pane: Split(
                              direction: Vertical,
                              panes: [
                                  (
                                      size: "100%",
                                      borders: "LEFT | RIGHT | TOP",
                                      border_symbols: Rounded,
                                      pane: Pane(AlbumArt)
                                  ),
                                  (
                                      size: "7",
                                      borders: "ALL",
                                      border_symbols: Inherited(parent: Rounded, top_left: "├", top_right: "┤",),
                                      border_title: [(kind: Text(" Lyrics "))],
                                      border_title_alignment: Right,
                                      pane: Pane(Lyrics)
                                  ),
                              ],
                          ),
                      ),
                      (
                          size: "65%",
                          pane: Split(
                              direction: Vertical,
                              panes: [
                                  (
                                      size: "3",
                                      borders: "ALL",
                                      border_symbols: Inherited(parent: Rounded, bottom_left: "├", bottom_right: "┤",),
                                      pane: Split(
                                          direction: Horizontal,
                                          panes: [
                                              (size: "1", pane: Pane(Empty())),
                                              (size: "100%", pane: Pane(QueueHeader())),
                                          ]
                                      )
                                  ),
                                  (
                                      size: "100%",
                                      borders: "LEFT | RIGHT | BOTTOM",
                                      border_symbols: Rounded,
                                      pane: Split(
                                          direction: Horizontal,
                                          panes: [
                                              (size: "1", pane: Pane(Empty())),
                                              (size: "100%", pane: Pane(Queue)),
                                          ]
                                      )
                                  ),
                              ],
                          )
                      ),
                  ],
              ),
          ),
          (
              name: "Playlists",
              borders: "ALL",
              border_symbols: Rounded,
              pane: Split(
                  size: "100%",
                  direction: Vertical,
                  panes: [(pane: Pane(Playlists), size: "100%", borders: "ALL", border_symbols: Rounded)],
              )
          ),
          (
              name: "Directories",
              borders: "ALL",
              border_symbols: Rounded,
              pane: Split(
                  size: "100%",
                  direction: Vertical,
                  panes: [(pane: Pane(Directories), size: "100%", borders: "ALL", border_symbols: Rounded)],
              )
          ),
          (
              name: "Artists",
              borders: "ALL",
              border_symbols: Rounded,
              pane: Split(
                  size: "100%",
                  direction: Vertical,
                  panes: [(pane: Pane(Artists), size: "100%", borders: "ALL", border_symbols: Rounded)],
              )
          ),
          (
              name: "Album Artists",
              borders: "ALL",
              border_symbols: Rounded,
              pane: Split(
                  size: "100%",
                  direction: Vertical,
                  panes: [(pane: Pane(AlbumArtists), size: "100%", borders: "ALL", border_symbols: Rounded)],
              )
          ),
          (
              name: "Albums",
              borders: "ALL",
              border_symbols: Rounded,
              pane: Split(
                  size: "100%",
                  direction: Vertical,
                  panes: [(pane: Pane(Albums), size: "100%", borders: "ALL", border_symbols: Rounded)],
              )
          ),
      ],
  )
''
