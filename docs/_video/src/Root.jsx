import { Composition } from 'remotion';
import { Byobu, FPS, LOOP } from './Byobu';

export const Root = () => (
  <Composition id="Byobu" component={Byobu} width={1920} height={1080} fps={FPS} durationInFrames={FPS * LOOP} />
);
