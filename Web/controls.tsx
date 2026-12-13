import type { ComponentProps } from 'react'
import { X } from 'lucide-react'
import * as Range from '@radix-ui/react-slider'
import * as Toggle from '@radix-ui/react-switch'
import * as Popup from '@radix-ui/react-popover'
import * as Modal from '@radix-ui/react-dialog'
import * as Menu from '@radix-ui/react-dropdown-menu'
import * as Context from '@radix-ui/react-context-menu'

export { Tabs, TabsList, TabsContent, TabsTrigger } from '@radix-ui/react-tabs'
export { Dialog, DialogTitle } from '@radix-ui/react-dialog'
export { Popover, PopoverTrigger, PopoverAnchor } from '@radix-ui/react-popover'
export { ContextMenu, ContextMenuTrigger, ContextMenuItem, ContextMenuCheckboxItem, ContextMenuSeparator } from '@radix-ui/react-context-menu'
export { DropdownMenu, DropdownMenuTrigger, DropdownMenuItem, DropdownMenuCheckboxItem, DropdownMenuLabel, DropdownMenuRadioGroup, DropdownMenuRadioItem, DropdownMenuSeparator } from '@radix-ui/react-dropdown-menu'

type ButtonProps = ComponentProps<'button'> & {
  variant: 'ghost' | 'outline' | 'emphasis' | 'secondary' | 'destructive'
  size?: 'icon' | 'icon-sm' | 'icon-navbar' | 'sm' | 'lg'
}

export function Button({ variant, size, ...props }: ButtonProps) {
  return <button type="button" data-button={variant} data-size={size} {...props} />
}

export function Input(props: ComponentProps<'input'>) {
  return <input data-field="" {...props} />
}

export function Switch(props: ComponentProps<typeof Toggle.Root>) {
  return <Toggle.Root data-slot="switch" {...props}><Toggle.Thumb /></Toggle.Root>
}

type SliderProps = ComponentProps<typeof Range.Root> & { label: string; suffix?: string }

export function Slider({ label, suffix, ...props }: SliderProps) {
  return <Range.Root data-slot="slider" {...props}>
    <Range.Track className="range-line"><Range.Range /></Range.Track>
    <Range.Thumb aria-label={label} aria-valuetext={suffix && props.value ? props.value[0] + suffix : undefined} />
  </Range.Root>
}

export function PopoverContent(props: ComponentProps<typeof Popup.Content>) {
  return <Popup.Portal><Popup.Content data-slot="popover-content" {...props} /></Popup.Portal>
}

export function DropdownMenuContent(props: ComponentProps<typeof Menu.Content>) {
  return <Menu.Portal><Menu.Content sideOffset={5} collisionPadding={8} {...props} /></Menu.Portal>
}

export function ContextMenuContent(props: ComponentProps<typeof Context.Content>) {
  return <Context.Portal><Context.Content collisionPadding={8} {...props} /></Context.Portal>
}

export function DialogContent({ children, closeLabel = '关闭', ...props }:
  ComponentProps<typeof Modal.Content> & { closeLabel?: string }) {
  return <Modal.Portal>
    <Modal.Overlay className="dialog-shade" />
    <Modal.Content {...props}>
      {children}
      <Modal.Close data-slot="dialog-close" aria-label={closeLabel}><X /></Modal.Close>
    </Modal.Content>
  </Modal.Portal>
}
