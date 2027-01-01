# theme.ron — rmpc's look (layout, borders, colors), as a RON file.
# rmpc/default.nix writes it to ~/.config/rmpc/themes/main.ron.
{ lib }:
''
  #![enable(implicit_some)]
  #![enable(unwrap_newtypes)]
  #![enable(unwrap_variant_newtypes)]
  (
      layout: Split(
          direction: Vertical,
          panes: [
              (
                  pane: Pane(Tabs),
                  borders: "RIGHT | LEFT | BOTTOM",
                  border_symbols: Rounded,
                  size: "2",
              ),
              (
                  pane: Pane(TabContent),
                  size: "100%",
              ),
              (
                  size: "3",
                  pane: Split(
                      direction: Horizontal,
                      panes: [
                          (
                              size: "12",
                              borders: "ALL",
                              border_symbols: Rounded,
                              pane: Component("input_mode")
                          ),
                          (
                              size: "100%",
                              borders: "TOP | BOTTOM | RIGHT",
                              border_symbols: Rounded,
                              border_title: [(kind: Text(" ")), (kind: Property(Status(QueueLength()))), (kind: Text(" songs / ")), (kind: Property(Status(QueueTimeTotal()))), (kind: Text(" total time "))],
                              border_title_alignment: Right,
                              pane: Component("progress_bar"),
                          ),
                      ]
                  ),
              ),
              // header, moved from the top of the screen to the bottom
              (
                  size: "4",
                  pane: Split(
                      direction: Horizontal,
                      panes: [
                          (
                              size: "35",
                              borders: "LEFT | RIGHT | BOTTOM | TOP",
                              border_symbols: Rounded,
                              pane: Component("header_left")
                          ),
                          (
                              size: "100%",
                              borders: "ALL",
                              border_symbols: Rounded,
                              pane: Component("header_center")
                          ),
                          (
                              // widened so the spelled-out toggle names fit
                              size: "44",
                              borders: "RIGHT | BOTTOM | TOP",
                              border_symbols: Rounded,
                              pane: Component("header_right")
                          ),
                      ]
                  )
              ),
          ],
      ),
      components: {
          "state": Pane(Property(
              content: [
                  (kind: Text("["), style: (fg: "@ui.warning@", modifiers: "Bold")),
                  (kind: Property(Status(StateV2( ))), style: (fg: "@ui.warning@", modifiers: "Bold")),
                  (kind: Text("]"), style: (fg: "@ui.warning@", modifiers: "Bold")),
              ], align: Left,
          )),
          "title": Pane(Property(
              content: [
                  (kind: Property(Song(Title)), style: (modifiers: "Bold"),
                      default: (kind: Text("No Song"), style: (modifiers: "Bold"))),
              ], align: Center, scroll_speed: 1
          )),
          "volume": Split(
              direction: Horizontal,
              panes: [
                  (size: "1", pane: Pane(Property(content: [(kind: Text(""))]))),
                  (size: "100%", pane: Pane(Volume(kind: Slider(symbols: (filled: "─", thumb: "●", track: "─"))))),
                  (size: "3", pane: Pane(Property(content: [(kind: Property(Status(Volume)), style: (fg: "@ui.accent@"))], align: Right))),
                  (size: "2", pane: Pane(Property(content: [(kind: Text("%"), style: (fg: "@ui.accent@"))]))),
              ]
          ),
          "elapsed_and_bitrate": Pane(Property(
              content: [
                  (kind: Property(Status(Elapsed))),
                  (kind: Text(" / ")),
                  (kind: Property(Status(Duration))),
                  (kind: Group([
                      (kind: Text(" (")),
                      (kind: Property(Status(Bitrate))),
                      (kind: Text(" kbps)")),
                  ])),
              ],
              align: Left,
          )),
          "artist_and_album": Pane(Property(
              content: [
                  (kind: Property(Song(Artist)), style: (fg: "@ui.warning@", modifiers: "Bold"),
                      default: (kind: Text("Unknown"), style: (fg: "@ui.warning@", modifiers: "Bold"))),
                  (kind: Text(" - ")),
                  (kind: Property(Song(Album)), default: (kind: Text("Unknown Album"))),
              ], align: Center, scroll_speed: 1
          )),
          // full names instead of the single-letter zxcv indicators
          "states": Split(
              direction: Horizontal,
              panes: [
                  (size: "1", pane: Pane(Empty())),
                  (size: "100%", pane: Pane(Property(content: [(kind: Property(Status(InputBuffer())), style: (fg: "@ui.accent@"), align: Left)]))),
                  (
                      size: "34",
                      pane: Pane(Property(content: [
                          (kind: Text("[", ), style: (fg: "@ui.accent@", modifiers: "Bold")),
                          (kind: Property(Status(RepeatV2(
                              on_label: "Repeat",
                              off_label: "Repeat",
                              on_style: (fg: "@ui.warning@", modifiers: "Bold"),
                              off_style: (fg: "@ui.accent@", modifiers: "Dim"),
                          )))),
                          (kind: Text(" ")),
                          (kind: Property(Status(RandomV2(
                              on_label: "Random",
                              off_label: "Random",
                              on_style: (fg: "@ui.warning@", modifiers: "Bold"),
                              off_style: (fg: "@ui.accent@", modifiers: "Dim"),
                          )))),
                          (kind: Text(" ")),
                          (kind: Property(Status(ConsumeV2(
                              on_label: "Consume",
                              off_label: "Consume",
                              oneshot_label: "Consume",
                              on_style: (fg: "@ui.warning@", modifiers: "Bold"),
                              off_style: (fg: "@ui.accent@", modifiers: "Dim"),
                              oneshot_style: (fg: "@ui.error@", modifiers: "Dim"),
                          )))),
                          (kind: Text(" ")),
                          (kind: Property(Status(SingleV2(
                              on_label: "Single",
                              off_label: "Single",
                              oneshot_label: "Single",
                              on_style: (fg: "@ui.warning@", modifiers: "Bold"),
                              off_style: (fg: "@ui.accent@", modifiers: "Dim"),
                              oneshot_style: (fg: "@ui.error@", modifiers: "Bold"),
                          )))),
                          (kind: Text("]"), style: (fg: "@ui.accent@", modifiers: "Bold")),
                      ], align: Right))
                  ),
              ]
          ),
          "input_mode": Pane(Property(
              content: [
                  (kind: Transform(Replace(content: (kind: Property(Status(InputMode()))), replacements: [
                      (match: "Normal", replace: (kind: Text(" NORMAL "), style: (fg: "@ui.bgAlt@", bg: "@ui.accent@"))),
                      (match: "Insert", replace: (kind: Text(" INSERT "), style: (fg: "@ui.bgAlt@", bg: "@ui.success@"))),
                  ])))
              ], align: Center
          )),
          "header_left": Split(
              direction: Vertical,
              panes: [
                  (size: "1", pane: Component("state")),
                  (size: "1", pane: Component("elapsed_and_bitrate")),
              ]
          ),
          "header_center": Split(
              direction: Vertical,
              panes: [
                  (size: "1", pane: Component("title")),
                  (size: "1", pane: Component("artist_and_album")),
              ]
          ),
          "header_right": Split(
              direction: Vertical,
              panes: [
                  (size: "1", pane: Component("volume")),
                  (size: "1", pane: Component("states")),
              ]
          ),
          "progress_bar": Split(
              direction: Horizontal,
              panes: [
                  (size: "1", pane: Pane(Empty())),
                  (size: "100%", pane: Pane(ProgressBar)),
                  (size: "1", pane: Pane(Empty())),
              ]
          )
      },
  )
''
