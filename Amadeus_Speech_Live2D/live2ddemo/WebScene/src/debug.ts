import type { Character } from './character';

/** 验证用的最小控件：列出模型实际有的动作组和表情，点一下播放。只在 ?debug 下出现。 */
export function mountDebugPanel(parent: HTMLElement, character: Character): () => void {
  const panel = document.createElement('div');
  panel.id = 'debug-panel';

  const addGroup = (title: string, items: { label: string; run: () => void }[]) => {
    const row = document.createElement('div');
    const heading = document.createElement('span');
    heading.textContent = title;
    row.appendChild(heading);
    for (const { label, run } of items) {
      const button = document.createElement('button');
      button.type = 'button';
      button.textContent = label;
      button.addEventListener('click', run);
      row.appendChild(button);
    }
    panel.appendChild(row);
  };

  addGroup(
    '动作',
    character.motions().map(({ group }) => ({ label: group, run: () => void character.playMotion(group) })),
  );
  addGroup('表情', [
    ...character.expressions().map((name) => ({ label: name, run: () => void character.setExpression(name) })),
    { label: '重置', run: () => character.resetExpression() },
  ]);

  parent.appendChild(panel);
  return () => panel.remove();
}
