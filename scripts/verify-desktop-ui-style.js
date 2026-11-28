// 作者: long。仅检查独立本地浏览器的界面，不创建预览任务或写入真实下载队列。
async (page) => {
  if (!['localhost', '127.0.0.1'].includes(new URL(page.url()).hostname)) {
    throw new Error('Run against a local FluxDown preview');
  }
  const results = [];
  for (const colorScheme of ['light', 'dark']) {
    await page.emulateMedia({ colorScheme, reducedMotion: 'reduce' });
    for (const width of [1280, 980]) {
      await page.setViewportSize({ width, height: 850 });
      await page.reload();
      await page.getByTestId('queue-page').waitFor();
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth > innerWidth);
      if (overflow) throw new Error(`Horizontal overflow at ${width}/${colorScheme}`);
      await page.screenshot({ path: `output/playwright/queue-${colorScheme}-${width}.png`, animations: 'disabled' });
      await page.getByTestId('new-task-button').click();
      await page.getByTestId('new-task-create').click();
      if (await page.getByRole('alert').textContent() !== '下载链接不能为空') throw new Error('Missing inline validation');
      await page.getByTestId('new-task-source').fill('https://example.com/download.zip');
      if (await page.getByTestId('new-task-file-name').inputValue() !== 'download.zip') throw new Error('Missing automatic name');
      await page.getByTestId('new-task-file-name').fill('custom.zip');
      await page.getByTestId('new-task-source').fill('https://example.com/changed.zip');
      if (await page.getByTestId('new-task-file-name').inputValue() !== 'custom.zip') throw new Error('Custom name overwritten');
      await page.screenshot({ path: `output/playwright/new-${colorScheme}-${width}.png`, animations: 'disabled' });
      await page.getByTestId('new-task-create').focus();
      await page.keyboard.press('Tab');
      if (!await page.getByTestId('new-task-paste').evaluate(element => element === document.activeElement)) throw new Error('Focus escaped modal');
      await page.keyboard.press('Escape');
      if (await page.getByTestId('new-task-dialog').count()) throw new Error('Escape did not close modal');
      await page.getByRole('button', { name: '设置', exact: true }).click();
      for (const section of ['general', 'download', 'protocol', 'storage', 'security', 'diagnostics']) {
        await page.locator(`[data-section="${section}"]`).click();
        if (!await page.locator('.settingsBlock').isVisible()) throw new Error(`Missing ${section}`);
      }
      await page.locator('[data-section="download"]').click();
      await page.screenshot({ path: `output/playwright/settings-${colorScheme}-${width}.png`, animations: 'disabled' });
      results.push({ colorScheme, width, passed: true });
    }
  }
  console.log(JSON.stringify(results));
}
