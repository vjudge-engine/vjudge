---
name: collapsible-sidebar-ui
description: 'Use when creating or updating a collapsible sidebar UI, dashboard layouts, or navigation menus with a floating toggle button. Ensures strict viewport bounds (h-screen), overflow management, and standard Chevron icons for expanding/collapsing.'
---

# Collapsible Sidebar UI Pattern

## When to Use
- Building or refactoring administrative dashboard layouts.
- Implementing a collapsible navigation sidebar (full width to icon-only width).
- Adding a toggle button that floats exactly on the border between the sidebar and main content.
- Fixing page scrolling issues (enforcing that only the main content area scrolls, not the entire window).

## Architecture & Layout Rules

### 1. Root Container
The outermost wrapper must strictly constrain the layout to the viewport and prevent window scrolling:
```tsx
<div className="flex text-neutral-950 h-screen w-full overflow-hidden">
  {/* Sidebar */}
  {/* Main Content */}
</div>
```

### 2. Sidebar Constraints
The sidebar must handle a smooth transition between open (`w-[240px]`) and collapsed (`w-[68px]`). Key classes required:
- `relative`: Required so the floating toggle button can be absolutely positioned against it.
- `transition-all duration-300`: Smooth collapsing animation.
- `h-screen shrink-0`: Ensures it takes up the full height without getting crushed.
- `overflow-visible`: **Crucial** so the absolute floating toggle button does not get cut off by the sidebar's bounding box.

```tsx
<aside
  className={`${
    isSidebarOpen ? "w-[240px] px-4" : "w-[68px] px-2 items-center"
  } relative transition-all duration-300 h-screen flex flex-col py-4 gap-1 border-r border-neutral-200 overflow-visible whitespace-nowrap shrink-0`}
>
```

### 3. Navigation List inside Sidebar
The inner `nav` container should handle its own scrolling if items overflow vertically, while hiding horizontal overspill:
```tsx
<nav className="flex flex-col gap-1 w-full flex-1 overflow-y-auto overflow-x-hidden">
```

### 4. Main Content Wrapper
The main content area must take up the remaining space and prevent vertical expansion, delegating scrolling to the inner `main` tag:
```tsx
<div className="flex-1 flex flex-col h-screen overflow-hidden">
  <header className="h-[56px] shrink-0 border-b">...</header>
  <main className="flex-1 overflow-y-auto">
    <Outlet /> {/* Or children */}
  </main>
</div>
```

### 5. Floating Toggle Button (The "Pill" Pattern)
Place the toggle button inside the `<aside>` at the very top, outside the normal flex flow. It should use `absolute` positioning to overlap the border.
- Target `right` coordinate with negative spacing (e.g., `-right-3`).
- Use standard `lucide-react` chevrons: `ChevronLeft` (to collapse) and `ChevronRight` (to expand).
  
```tsx
<button
  onClick={() => setIsSidebarOpen(!isSidebarOpen)}
  className="absolute -right-3 top-5 flex h-6 w-6 items-center justify-center rounded-full border border-neutral-200 bg-white text-neutral-500 shadow-sm z-50 cursor-pointer hover:text-neutral-900"
>
  {isSidebarOpen ? <ChevronLeft className="size-4" /> : <ChevronRight className="size-4" />}
</button>
```

## Implementation Checklist
- [ ] Root is `h-screen w-full overflow-hidden`.
- [ ] Sidebar is `relative` and `overflow-visible`.
- [ ] Inner `nav` is `overflow-y-auto overflow-x-hidden`.
- [ ] Navigation Item texts, labels, and titles disappear or display conditionally based on `isSidebarOpen`.
- [ ] Icons center themselves when `isSidebarOpen` is false.
- [ ] Floating toggle button uses absolute positioning extending over the right border.