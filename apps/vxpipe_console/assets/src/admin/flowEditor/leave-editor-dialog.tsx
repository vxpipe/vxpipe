import { AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent, AlertDialogDescription, AlertDialogFooter, AlertDialogHeader, AlertDialogTitle } from "../components/ui/alert-dialog";

export function LeaveEditorDialog({ intent, onCancel, onConfirm, testing, dirty }: { testing?: boolean; dirty?: boolean; intent: "leave" | "reload" | null; onCancel: () => void; onConfirm: () => void }) {
  const finish = intent === "reload" ? "End call and reload" : "End call and leave";
  const discard = intent === "reload" ? "Reloading replaces them with the latest saved revision." : "Leaving this page discards them.";
  return <AlertDialog open={intent !== null} onOpenChange={(open) => { if (!open) onCancel(); }}><AlertDialogContent>
    <AlertDialogHeader><AlertDialogTitle>{testing ? finish + "?" : intent === "reload" ? "Reload and discard changes?" : "Leave with unsaved changes?"}</AlertDialogTitle>
      <AlertDialogDescription>{testing && "Your test call will end and its details will close."}
        {(!testing || dirty) && ` Your changes in this tab have not been saved. ${discard}`}</AlertDialogDescription>
    </AlertDialogHeader><AlertDialogFooter><AlertDialogCancel>Keep editing</AlertDialogCancel>
      <AlertDialogAction onClick={onConfirm}>{testing ? finish : intent === "reload" ? "Reload latest revision" : "Leave page"}</AlertDialogAction>
    </AlertDialogFooter>
  </AlertDialogContent></AlertDialog>;
}
