home: {
  Label = "org.example.homelab.keepsake";
  ProgramArguments = [
    "${home}/Applications/Keepsake.app/Contents/MacOS/Keepsake"
    "--scheduled"
  ];
  StartCalendarInterval = {
    Day = 1;
    Hour = 19;
    Minute = 15;
  };
  ProcessType = "Background";
  LowPriorityIO = true;
  StandardOutPath = "${home}/Library/Logs/homelab/keepsake.log";
  StandardErrorPath = "${home}/Library/Logs/homelab/keepsake.error.log";
}
